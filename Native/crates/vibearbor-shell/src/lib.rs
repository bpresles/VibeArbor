//! Embedded zero-fork POSIX shell C ABI implementation matching `vibearbor_shell_ffi.h`.

mod arith;
mod awk;
mod builtins;
mod crypto_utils;
mod diff;
mod eval;
mod fs_utils;
mod gitignore;
mod jq;
mod output;
mod pager;
mod parser;
mod regex_engine;
mod rtk;
mod sandbox;
mod search;
mod sed;
mod text_utils;

use std::collections::BTreeMap;
use std::ffi::{c_char, c_void, CStr, CString};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::PathBuf;
use std::ptr;
use std::sync::atomic::{AtomicBool, AtomicU16, AtomicU8, Ordering};
use std::sync::{Arc, Mutex};

use eval::{eval_script, ShellSession, VibeArborExternalCmdFn};
use sandbox::{canonicalize_or_normalize, SandboxPolicy};

const SHELL_VERSION: &[u8] = b"vibearbor-shell 0.1.0\0";

/// Opaque handle representing an isolated shell session.
pub struct VibeArborShellHandle {
    interrupt_flag: Arc<AtomicBool>,
    ext_allow_live_stream: Arc<AtomicBool>,
    ext_stdout_is_tty: Arc<AtomicBool>,
    ext_no_color: Arc<AtomicBool>,
    ext_term_cols: Arc<AtomicU16>,
    ext_pager_policy: Arc<AtomicU8>,
    ext_pager_requested: Arc<AtomicBool>,
    session: Mutex<ShellSession>,
}

/// C-compatible command evaluation result matching `VibeArborShellEvalResult`.
#[repr(C)]
pub struct VibeArborShellEvalResult {
    pub exit_code: i32,
    pub stdout_utf8: *mut c_char,
    pub stderr_utf8: *mut c_char,
    pub cwd_utf8: *mut c_char,
}

/// Extended command evaluation result including optional JSON pager request payload.
#[repr(C)]
pub struct VibeArborShellEvalResultEx {
    pub exit_code: i32,
    pub stdout_utf8: *mut c_char,
    pub stderr_utf8: *mut c_char,
    pub cwd_utf8: *mut c_char,
    pub pager_json_utf8: *mut c_char,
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

fn make_eval_result(
    exit_code: i32,
    stdout: &str,
    stderr: &str,
    cwd: &str,
) -> VibeArborShellEvalResult {
    VibeArborShellEvalResult {
        exit_code,
        stdout_utf8: into_c_string_ptr(stdout),
        stderr_utf8: into_c_string_ptr(stderr),
        cwd_utf8: into_c_string_ptr(cwd),
    }
}

fn make_eval_result_ex(
    exit_code: i32,
    stdout: &str,
    stderr: &str,
    cwd: &str,
    pager_json: Option<&str>,
) -> VibeArborShellEvalResultEx {
    VibeArborShellEvalResultEx {
        exit_code,
        stdout_utf8: into_c_string_ptr(stdout),
        stderr_utf8: into_c_string_ptr(stderr),
        cwd_utf8: into_c_string_ptr(cwd),
        pager_json_utf8: pager_json.map(into_c_string_ptr).unwrap_or(ptr::null_mut()),
    }
}

/// Returns a static NUL-terminated shell runtime version string.
#[no_mangle]
pub extern "C" fn vibearbor_shell_version() -> *const c_char {
    SHELL_VERSION.as_ptr().cast()
}

/// Creates a new isolated shell session handle.
///
/// # Safety
/// - `initial_cwd` must be a valid NUL-terminated UTF-8 string.
/// - `env_json`, if non-null, must be a valid NUL-terminated UTF-8 string.
/// - `ext_ctx` is stored opaquely and passed verbatim to `ext_cb`.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_shell_create(
    initial_cwd: *const c_char,
    env_json: *const c_char,
    ext_cb: Option<VibeArborExternalCmdFn>,
    ext_ctx: *mut c_void,
) -> *mut VibeArborShellHandle {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if initial_cwd.is_null() {
            return ptr::null_mut();
        }
        // SAFETY: Caller guarantees `initial_cwd` is a valid NUL-terminated C string.
        let Ok(cwd_str) = unsafe { CStr::from_ptr(initial_cwd) }.to_str() else {
            return ptr::null_mut();
        };
        if cwd_str.is_empty() {
            return ptr::null_mut();
        }

        let raw_path = PathBuf::from(cwd_str);
        let cwd = canonicalize_or_normalize(&raw_path);

        let mut env = BTreeMap::new();
        if !env_json.is_null() {
            // SAFETY: Caller guarantees `env_json` is a valid NUL-terminated C string when non-null.
            if let Ok(json_str) = unsafe { CStr::from_ptr(env_json) }.to_str() {
                if !json_str.trim().is_empty() {
                    if let Ok(serde_json::Value::Object(map)) =
                        serde_json::from_str::<serde_json::Value>(json_str)
                    {
                        for (k, v) in map {
                            let val_str = match v {
                                serde_json::Value::String(s) => s,
                                serde_json::Value::Number(n) => n.to_string(),
                                serde_json::Value::Bool(b) => b.to_string(),
                                serde_json::Value::Null => String::new(),
                                other => other.to_string(),
                            };
                            env.insert(k, val_str);
                        }
                    }
                }
            }
        }

        let sandbox = SandboxPolicy::from_session_init(&cwd, &env);
        if !cwd.starts_with(&sandbox.root) || sandbox.is_protected_db_path(&cwd) {
            return ptr::null_mut();
        }

        let cwd_display = cwd.to_string_lossy().into_owned();
        env.entry("PWD".to_string())
            .or_insert_with(|| cwd_display.clone());
        env.entry("OLDPWD".to_string()).or_insert(cwd_display);
        env.entry("HOME".to_string())
            .or_insert_with(|| cwd.to_string_lossy().into_owned());
        env.entry("PATH".to_string())
            .or_insert_with(|| "/usr/local/bin:/usr/bin:/bin".to_string());
        env.entry("SHELL".to_string())
            .or_insert_with(|| "vibearbor-shell".to_string());
        env.entry("TERM".to_string())
            .or_insert_with(|| "xterm-256color".to_string());

        let ext_allow_live_stream = Arc::new(AtomicBool::new(false));
        let ext_stdout_is_tty = Arc::new(AtomicBool::new(false));
        let ext_no_color = Arc::new(AtomicBool::new(false));
        let ext_term_cols = Arc::new(AtomicU16::new(80));
        let ext_pager_policy = Arc::new(AtomicU8::new(0));
        let ext_pager_requested = Arc::new(AtomicBool::new(false));
        let handle = VibeArborShellHandle {
            interrupt_flag: Arc::new(AtomicBool::new(false)),
            ext_allow_live_stream: Arc::clone(&ext_allow_live_stream),
            ext_stdout_is_tty: Arc::clone(&ext_stdout_is_tty),
            ext_no_color: Arc::clone(&ext_no_color),
            ext_term_cols: Arc::clone(&ext_term_cols),
            ext_pager_policy: Arc::clone(&ext_pager_policy),
            ext_pager_requested: Arc::clone(&ext_pager_requested),
            session: Mutex::new(ShellSession {
                cwd,
                sandbox,
                env,
                last_exit_code: 0,
                pipestatus: vec![0],
                pipefail: false,
                ext_cb,
                ext_ctx: ext_ctx as usize,
                ext_allow_live_stream,
                is_tty: false,
                term_cols: 80,
                term_rows: 24,
                pending_pager: None,
                ext_stdout_is_tty,
                ext_no_color,
                ext_term_cols,
                ext_pager_policy,
                ext_pager_requested,
                subst_depth: 0,
                loop_depth: 0,
                stdin_cursor: None,
            }),
        };

        Box::into_raw(Box::new(handle))
    }));

    result.unwrap_or(ptr::null_mut())
}

/// Destroys a shell handle previously created by `vibearbor_shell_create`.
///
/// # Safety
/// `handle` must be null or a valid pointer returned by `vibearbor_shell_create`
/// that has not already been destroyed.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_shell_destroy(handle: *mut VibeArborShellHandle) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if !handle.is_null() {
            // SAFETY: Caller guarantees `handle` is uniquely owned and allocated via Box::into_raw.
            unsafe {
                let _ = Box::from_raw(handle);
            }
        }
    }));
}

unsafe fn eval_with_tty_options(
    handle: *mut VibeArborShellHandle,
    command_line: *const c_char,
    is_tty: bool,
    term_cols: u16,
    term_rows: u16,
) -> VibeArborShellEvalResultEx {
    if handle.is_null() {
        return make_eval_result_ex(1, "", "vibearbor-shell: null shell handle\n", "", None);
    }
    if command_line.is_null() {
        return make_eval_result_ex(2, "", "vibearbor-shell: null command_line\n", "", None);
    }

    // SAFETY: Caller guarantees `command_line` is a valid NUL-terminated string.
    let Ok(cmd_str) = unsafe { CStr::from_ptr(command_line) }.to_str() else {
        return make_eval_result_ex(
            2,
            "",
            "vibearbor-shell: command_line is not valid UTF-8\n",
            "",
            None,
        );
    };

    // SAFETY: Caller guarantees `handle` points to a live `VibeArborShellHandle`.
    let handle_ref = unsafe { &*handle };
    handle_ref.interrupt_flag.store(false, Ordering::SeqCst);

    let mut session = handle_ref
        .session
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());

    session.is_tty = is_tty;
    session.term_cols = if term_cols == 0 { 80 } else { term_cols };
    session.term_rows = if term_rows == 0 { 24 } else { term_rows };
    let out = eval_script(&mut session, cmd_str, &handle_ref.interrupt_flag);
    session.is_tty = false;
    let cwd_str = session.cwd.to_string_lossy();
    let pager_json = out.pager.as_ref().map(|p| p.to_json_string());
    make_eval_result_ex(
        out.exit_code,
        &out.stdout,
        &out.stderr,
        &cwd_str,
        pager_json.as_deref(),
    )
}

/// Evaluates a POSIX shell command line in the isolated session.
///
/// # Safety
/// - `handle` must be null or a valid pointer returned by `vibearbor_shell_create`.
/// - `command_line` must be null or a valid NUL-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_shell_eval(
    handle: *mut VibeArborShellHandle,
    command_line: *const c_char,
) -> VibeArborShellEvalResult {
    let result = catch_unwind(AssertUnwindSafe(|| {
        let ex = unsafe { eval_with_tty_options(handle, command_line, false, 80, 24) };
        if !ex.pager_json_utf8.is_null() {
            unsafe { vibearbor_shell_free_string(ex.pager_json_utf8) };
        }
        VibeArborShellEvalResult {
            exit_code: ex.exit_code,
            stdout_utf8: ex.stdout_utf8,
            stderr_utf8: ex.stderr_utf8,
            cwd_utf8: ex.cwd_utf8,
        }
    }));

    result.unwrap_or_else(|_| {
        make_eval_result(1, "", "vibearbor-shell: internal panic recovered\n", "")
    })
}

/// Evaluates a POSIX shell command line with explicit TTY dimensions and interactive state.
///
/// # Safety
/// - `handle` must be null or a valid pointer returned by `vibearbor_shell_create`.
/// - `command_line` must be null or a valid NUL-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_shell_eval_ex(
    handle: *mut VibeArborShellHandle,
    command_line: *const c_char,
    is_tty: u8,
    term_cols: u16,
    term_rows: u16,
) -> VibeArborShellEvalResultEx {
    let result = catch_unwind(AssertUnwindSafe(|| unsafe {
        eval_with_tty_options(handle, command_line, is_tty != 0, term_cols, term_rows)
    }));

    result.unwrap_or_else(|_| {
        make_eval_result_ex(
            1,
            "",
            "vibearbor-shell: internal panic recovered\n",
            "",
            None,
        )
    })
}

/// Signals interruption (`SIGINT` equivalent) to an in-flight `vibearbor_shell_eval` call.
///
/// # Safety
/// `handle` must be null or a valid pointer returned by `vibearbor_shell_create`.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_shell_interrupt(handle: *mut VibeArborShellHandle) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if !handle.is_null() {
            // SAFETY: Caller guarantees `handle` points to a live `VibeArborShellHandle`.
            let handle_ref = unsafe { &*handle };
            handle_ref.interrupt_flag.store(true, Ordering::SeqCst);
        }
    }));
}

/// Returns `1` if the currently executing external command callback may stream
/// live output directly to the UI, or `0` if stdout/stderr is redirected or piped.
///
/// Lock-free: safe to call synchronously from inside `VibeArborExternalCmdFn` while
/// `vibearbor_shell_eval` holds the session mutex.
///
/// # Safety
/// `handle` must be null or a valid pointer returned by `vibearbor_shell_create`.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_shell_external_allows_streaming(
    handle: *const VibeArborShellHandle,
) -> u8 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            return 0;
        }
        // SAFETY: Caller guarantees `handle` points to a live `VibeArborShellHandle`.
        let handle_ref = unsafe { &*handle };
        u8::from(handle_ref.ext_allow_live_stream.load(Ordering::SeqCst))
    }));

    result.unwrap_or(0)
}

/// Returns `1` if the currently executing external command's stdout is connected to an interactive TTY.
///
/// # Safety
/// `handle` must be null or a valid pointer returned by `vibearbor_shell_create`.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_shell_external_stdout_is_tty(
    handle: *const VibeArborShellHandle,
) -> u8 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            return 0;
        }
        // SAFETY: Caller guarantees `handle` points to a live `VibeArborShellHandle`.
        let handle_ref = unsafe { &*handle };
        u8::from(handle_ref.ext_stdout_is_tty.load(Ordering::SeqCst))
    }));

    result.unwrap_or(0)
}

/// Returns `1` if `NO_COLOR` is non-empty in the active external command environment.
///
/// # Safety
/// `handle` must be null or a valid pointer returned by `vibearbor_shell_create`.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_shell_external_no_color(
    handle: *const VibeArborShellHandle,
) -> u8 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            return 0;
        }
        // SAFETY: Caller guarantees `handle` points to a live `VibeArborShellHandle`.
        let handle_ref = unsafe { &*handle };
        u8::from(handle_ref.ext_no_color.load(Ordering::SeqCst))
    }));

    result.unwrap_or(0)
}

/// Returns the active terminal column width for the currently executing external command.
///
/// # Safety
/// `handle` must be null or a valid pointer returned by `vibearbor_shell_create`.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_shell_external_term_cols(
    handle: *const VibeArborShellHandle,
) -> u16 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            return 80;
        }
        // SAFETY: Caller guarantees `handle` points to a live `VibeArborShellHandle`.
        let handle_ref = unsafe { &*handle };
        handle_ref.ext_term_cols.load(Ordering::SeqCst)
    }));

    result.unwrap_or(80)
}

/// Returns the pager environment policy code (`0..3`) for the currently executing external command.
///
/// # Safety
/// `handle` must be null or a valid pointer returned by `vibearbor_shell_create`.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_shell_external_pager_policy(
    handle: *const VibeArborShellHandle,
) -> u8 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            return 0;
        }
        // SAFETY: Caller guarantees `handle` points to a live `VibeArborShellHandle`.
        let handle_ref = unsafe { &*handle };
        handle_ref.ext_pager_policy.load(Ordering::SeqCst)
    }));

    result.unwrap_or(0)
}

/// Signals that the currently executing external command requested auto-paging of its stdout.
///
/// # Safety
/// `handle` must be null or a valid pointer returned by `vibearbor_shell_create`.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_shell_external_request_pager(
    handle: *const VibeArborShellHandle,
) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if !handle.is_null() {
            // SAFETY: Caller guarantees `handle` points to a live `VibeArborShellHandle`.
            let handle_ref = unsafe { &*handle };
            handle_ref.ext_pager_requested.store(true, Ordering::SeqCst);
        }
    }));
}

/// Frees the heap-allocated UTF-8 strings inside `VibeArborShellEvalResult`.
///
/// # Safety
/// Each non-null string field must have been allocated by `vibearbor-shell` and not yet freed.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_shell_eval_result_free(result: VibeArborShellEvalResult) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Each pointer is freed at most once via `vibearbor_shell_free_string`.
        unsafe {
            vibearbor_shell_free_string(result.stdout_utf8);
            vibearbor_shell_free_string(result.stderr_utf8);
            vibearbor_shell_free_string(result.cwd_utf8);
        }
    }));
}

/// Frees the heap-allocated UTF-8 strings inside `VibeArborShellEvalResultEx`.
///
/// # Safety
/// Each non-null string field must have been allocated by `vibearbor-shell` and not yet freed.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_shell_eval_result_ex_free(result: VibeArborShellEvalResultEx) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Each pointer is freed at most once via `vibearbor_shell_free_string`.
        unsafe {
            vibearbor_shell_free_string(result.stdout_utf8);
            vibearbor_shell_free_string(result.stderr_utf8);
            vibearbor_shell_free_string(result.cwd_utf8);
            vibearbor_shell_free_string(result.pager_json_utf8);
        }
    }));
}

/// Allocates a NUL-terminated UTF-8 string owned by Rust's allocator.
///
/// External command callbacks MUST allocate `out_stdout_utf8` and
/// `out_stderr_utf8` via this function so `vibearbor-shell` can safely reclaim them.
///
/// # Safety
/// `s` must be null or a valid NUL-terminated C string.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_shell_alloc_string(s: *const c_char) -> *mut c_char {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if s.is_null() {
            return ptr::null_mut();
        }
        // SAFETY: Caller guarantees `s` is a valid NUL-terminated C string.
        let bytes = unsafe { CStr::from_ptr(s) }.to_bytes();
        match CString::new(bytes) {
            Ok(cstr) => cstr.into_raw(),
            Err(_) => ptr::null_mut(),
        }
    }));

    result.unwrap_or(ptr::null_mut())
}

/// Frees a single heap-allocated UTF-8 string returned by `vibearbor-shell`.
///
/// # Safety
/// `s` must be null or a pointer previously allocated by `CString::into_raw` and not yet freed.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_shell_free_string(s: *mut c_char) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if !s.is_null() {
            // SAFETY: Allocated by `CString::into_raw`.
            unsafe {
                let _ = CString::from_raw(s);
            }
        }
    }));
}

/// Compresses command output using the pure-Rust RTK compressor for LLM consumption.
///
/// Returns a heap-allocated NUL-terminated JSON string that must be freed via
/// `vibearbor_shell_free_string`.
///
/// # Safety
/// Non-null `command_utf8` and `output_utf8` pointers must be valid NUL-terminated C strings.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_shell_rtk_compress(
    command_utf8: *const c_char,
    output_utf8: *const c_char,
    max_chars: u32,
    force_enable: u8,
) -> *mut c_char {
    let result = catch_unwind(AssertUnwindSafe(|| {
        let command = if command_utf8.is_null() {
            String::new()
        } else {
            // SAFETY: Caller guarantees `command_utf8` is a valid NUL-terminated C string.
            unsafe { CStr::from_ptr(command_utf8) }
                .to_string_lossy()
                .into_owned()
        };
        let output = if output_utf8.is_null() {
            String::new()
        } else {
            // SAFETY: Caller guarantees `output_utf8` is a valid NUL-terminated C string.
            unsafe { CStr::from_ptr(output_utf8) }
                .to_string_lossy()
                .into_owned()
        };
        let res = rtk::compress_and_record(
            &command,
            &output,
            max_chars as usize,
            force_enable != 0,
        );
        into_c_string_ptr(&res.to_json_string())
    }));

    result.unwrap_or(ptr::null_mut())
}

/// Returns `1` if RTK compression is globally enabled, `0` otherwise.
#[no_mangle]
pub extern "C" fn vibearbor_shell_rtk_is_enabled() -> u8 {
    catch_unwind(AssertUnwindSafe(|| u8::from(rtk::is_enabled()))).unwrap_or(0)
}

/// Globally enables (`enabled != 0`) or disables (`enabled == 0`) RTK compression.
#[no_mangle]
pub extern "C" fn vibearbor_shell_rtk_set_enabled(enabled: u8) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        rtk::set_enabled(enabled != 0);
    }));
}

/// Sets (or clears, if null or empty) the trusted host-configured RTK stats path.
///
/// # Safety
/// `path_utf8`, if non-null, must be a valid NUL-terminated UTF-8 C string.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_shell_rtk_set_stats_path(path_utf8: *const c_char) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if path_utf8.is_null() {
            rtk::set_stats_path(None);
            return;
        }
        // SAFETY: Caller guarantees `path_utf8` is a valid NUL-terminated C string when non-null.
        let Ok(path_str) = unsafe { CStr::from_ptr(path_utf8) }.to_str() else {
            return;
        };
        if path_str.trim().is_empty() {
            rtk::set_stats_path(None);
        } else {
            rtk::set_stats_path(Some(path_str));
        }
    }));
}

/// Returns the current RTK stats snapshot as a heap-allocated JSON string.
///
/// The caller must free the returned pointer with `vibearbor_shell_free_string`.
#[no_mangle]
pub extern "C" fn vibearbor_shell_rtk_stats_json() -> *mut c_char {
    let result = catch_unwind(AssertUnwindSafe(|| {
        into_c_string_ptr(&rtk::stats_json_string())
    }));

    result.unwrap_or(ptr::null_mut())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::path::Path;
    use std::time::{SystemTime, UNIX_EPOCH};

    struct TempDir {
        path: PathBuf,
    }

    impl TempDir {
        fn new(prefix: &str) -> Self {
            let unique = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos();
            let path = std::env::temp_dir().join(format!(
                "vibearbor-shell-{prefix}-{}-{unique}",
                std::process::id()
            ));
            fs::create_dir_all(&path).unwrap();
            Self {
                path: fs::canonicalize(&path).unwrap_or(path),
            }
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.path);
        }
    }

    struct OwnedEval {
        exit_code: i32,
        stdout: String,
        stderr: String,
        cwd: String,
    }

    fn eval_c(handle: *mut VibeArborShellHandle, cmd: &str) -> OwnedEval {
        let c_cmd = CString::new(cmd).unwrap();
        let res = unsafe { vibearbor_shell_eval(handle, c_cmd.as_ptr()) };
        let stdout = if res.stdout_utf8.is_null() {
            String::new()
        } else {
            unsafe { CStr::from_ptr(res.stdout_utf8) }
                .to_string_lossy()
                .into_owned()
        };
        let stderr = if res.stderr_utf8.is_null() {
            String::new()
        } else {
            unsafe { CStr::from_ptr(res.stderr_utf8) }
                .to_string_lossy()
                .into_owned()
        };
        let cwd = if res.cwd_utf8.is_null() {
            String::new()
        } else {
            unsafe { CStr::from_ptr(res.cwd_utf8) }
                .to_string_lossy()
                .into_owned()
        };
        let exit_code = res.exit_code;
        unsafe { vibearbor_shell_eval_result_free(res) };
        OwnedEval {
            exit_code,
            stdout,
            stderr,
            cwd,
        }
    }

    fn create_shell(
        cwd: &Path,
        env_json: Option<&str>,
        ext_cb: Option<VibeArborExternalCmdFn>,
        ext_ctx: *mut c_void,
    ) -> *mut VibeArborShellHandle {
        let c_cwd = CString::new(cwd.to_str().unwrap()).unwrap();
        let c_env = env_json.map(|s| CString::new(s).unwrap());
        let env_ptr = c_env.as_ref().map(|c| c.as_ptr()).unwrap_or(ptr::null());
        let h = unsafe { vibearbor_shell_create(c_cwd.as_ptr(), env_ptr, ext_cb, ext_ctx) };
        assert!(!h.is_null());
        h
    }

    #[test]
    fn version_and_null_pointer_safety() {
        let v_ptr = vibearbor_shell_version();
        assert!(!v_ptr.is_null());
        let v = unsafe { CStr::from_ptr(v_ptr) }.to_str().unwrap();
        assert!(v.contains("vibearbor-shell"));

        assert!(
            unsafe { vibearbor_shell_create(ptr::null(), ptr::null(), None, ptr::null_mut()) }
                .is_null()
        );

        let empty = CString::new("").unwrap();
        assert!(unsafe {
            vibearbor_shell_create(empty.as_ptr(), ptr::null(), None, ptr::null_mut())
        }
        .is_null());

        unsafe { vibearbor_shell_destroy(ptr::null_mut()) };
        unsafe { vibearbor_shell_interrupt(ptr::null_mut()) };
        unsafe { vibearbor_shell_free_string(ptr::null_mut()) };

        let res_null_h = unsafe { vibearbor_shell_eval(ptr::null_mut(), empty.as_ptr()) };
        assert_ne!(res_null_h.exit_code, 0);
        unsafe { vibearbor_shell_eval_result_free(res_null_h) };

        let tmp = TempDir::new("null-safety");
        let h = create_shell(&tmp.path, None, None, ptr::null_mut());
        let res_null_cmd = unsafe { vibearbor_shell_eval(h, ptr::null()) };
        assert_ne!(res_null_cmd.exit_code, 0);
        unsafe { vibearbor_shell_eval_result_free(res_null_cmd) };
        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn pipelines_jq_sort_uniq_cut_tr_wc() {
        let tmp = TempDir::new("pipelines");
        let h = create_shell(
            &tmp.path,
            Some(r#"{"GREETING":"hi"}"#),
            None,
            ptr::null_mut(),
        );

        let r1 = eval_c(h, r#"echo '{"ok":true,"n":42}' | jq -r .ok"#);
        assert_eq!(r1.exit_code, 0);
        assert_eq!(r1.stdout, "true\n");

        let r2 = eval_c(h, r#"echo '{"a":{"b":"val"}}' | jq -r .a.b"#);
        assert_eq!(r2.exit_code, 0);
        assert_eq!(r2.stdout, "val\n");

        let r3 = eval_c(h, r#"printf "b\na\nb\n" | sort | uniq"#);
        assert_eq!(r3.exit_code, 0);
        assert_eq!(r3.stdout, "a\nb\n");

        let r4 = eval_c(h, r#"printf "a:b:c\n" | cut -d : -f 2 | tr 'a-z' 'A-Z'"#);
        assert_eq!(r4.exit_code, 0);
        assert_eq!(r4.stdout, "B\n");

        let r5 = eval_c(h, r#"printf "one two\nthree\n" | wc -l"#);
        assert_eq!(r5.exit_code, 0);
        assert_eq!(r5.stdout.trim(), "2");

        let r6 = eval_c(h, r#"echo "$GREETING world""#);
        assert_eq!(r6.exit_code, 0);
        assert_eq!(r6.stdout, "hi world\n");

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn logical_operators_redirections_and_assignments() {
        let tmp = TempDir::new("logic-redir");
        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        let r1 = eval_c(h, "true && echo yes || echo no");
        assert_eq!(r1.exit_code, 0);
        assert_eq!(r1.stdout, "yes\n");

        let r2 = eval_c(h, "false && echo yes || echo fallback");
        assert_eq!(r2.exit_code, 0);
        assert_eq!(r2.stdout, "fallback\n");

        let r3 = eval_c(
            h,
            "echo first > out.txt; echo second >> out.txt; cat out.txt",
        );
        assert_eq!(r3.exit_code, 0);
        assert_eq!(r3.stdout, "first\nsecond\n");

        // 2>&1 captures stderr into pipeline stdout
        let r4 = eval_c(h, "ls missing_file_xyz 2>&1 | grep -i 'no such'");
        assert_eq!(r4.exit_code, 0);
        assert!(r4.stdout.to_lowercase().contains("no such"));
        assert_eq!(r4.stderr, "");

        // 2>/dev/null silences stderr
        let r5 = eval_c(h, "ls missing_file_xyz 2>/dev/null");
        assert_ne!(r5.exit_code, 0);
        assert_eq!(r5.stderr, "");

        // Session assignment vs inline command assignment
        let r6 = eval_c(h, "FOO=session_val; BAR=inline env | grep -E 'FOO=|BAR='");
        assert_eq!(r6.exit_code, 0);
        assert!(r6.stdout.contains("FOO=session_val"));
        assert!(r6.stdout.contains("BAR=inline"));

        let r7 = eval_c(h, "echo \"[$FOO][$BAR]\"");
        assert_eq!(r7.stdout, "[session_val][]\n");

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn isolated_cwd_across_concurrent_handles_and_subshells() {
        let tmp1 = TempDir::new("iso1");
        let tmp2 = TempDir::new("iso2");
        let sub = tmp1.path.join("nested");
        fs::create_dir_all(&sub).unwrap();

        let h1 = create_shell(&tmp1.path, None, None, ptr::null_mut());
        let h2 = create_shell(&tmp2.path, None, None, ptr::null_mut());

        // Subshell cd does not mutate parent cwd or env
        let sub_res = eval_c(h1, "(cd nested && pwd && X=sub); pwd; echo \"X=$X\"");
        assert_eq!(sub_res.exit_code, 0);
        let expected_lines = format!("{}\n{}\nX=\n", sub.display(), tmp1.path.display());
        assert_eq!(sub_res.stdout, expected_lines);
        assert_eq!(sub_res.cwd, tmp1.path.to_string_lossy());

        // Mutate h1 cwd; h2 remains isolated
        let cd1 = eval_c(h1, "cd nested && pwd");
        assert_eq!(cd1.exit_code, 0);
        assert_eq!(cd1.cwd, sub.to_string_lossy());

        let pwd2 = eval_c(h2, "pwd");
        assert_eq!(pwd2.exit_code, 0);
        assert_eq!(pwd2.stdout, format!("{}\n", tmp2.path.display()));
        assert_eq!(pwd2.cwd, tmp2.path.to_string_lossy());

        unsafe {
            vibearbor_shell_destroy(h1);
            vibearbor_shell_destroy(h2);
        }
    }

    #[test]
    fn rg_respects_gitignore_and_flags() {
        let tmp = TempDir::new("rg");
        fs::write(tmp.path.join(".gitignore"), "*.log\nignored_dir/\n").unwrap();
        fs::create_dir_all(tmp.path.join("src")).unwrap();
        fs::create_dir_all(tmp.path.join("ignored_dir")).unwrap();
        fs::write(
            tmp.path.join("src/main.rs"),
            "fn main() {\n    println!(\"Hello VibeArbor\");\n}\n",
        )
        .unwrap();
        fs::write(tmp.path.join("app.log"), "Hello from ignored log\n").unwrap();
        fs::write(
            tmp.path.join("ignored_dir/secret.txt"),
            "Hello from ignored dir\n",
        )
        .unwrap();

        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        let r_files = eval_c(h, "rg --files");
        assert_eq!(r_files.exit_code, 0);
        assert_eq!(r_files.stdout, "src/main.rs\n");

        let r_match = eval_c(h, "rg -i -n vibearbor");
        assert_eq!(r_match.exit_code, 0);
        assert!(r_match.stdout.contains("src/main.rs:2:"));
        assert!(!r_match.stdout.contains("app.log"));
        assert!(!r_match.stdout.contains("secret.txt"));

        let r_l = eval_c(h, "rg -l Hello");
        assert_eq!(r_l.exit_code, 0);
        assert_eq!(r_l.stdout, "src/main.rs\n");

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn docker_stub_explains_sandbox_and_alternatives() {
        let tmp = TempDir::new("docker");
        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        let r = eval_c(h, "docker compose up");
        assert_eq!(r.exit_code, 1);
        assert!(r.stderr.contains("bun:sqlite"));
        assert!(r.stderr.contains("PGlite"));
        assert!(r.stderr.contains(".env"));

        let r2 = eval_c(h, "docker-compose ps");
        assert_eq!(r2.exit_code, 1);
        assert!(r2.stderr.contains("unavailable on iPadOS"));
        assert!(!r2.stderr.contains("App Store"));
        assert!(!r2.stderr.contains("2.5.2"));

        unsafe { vibearbor_shell_destroy(h) };
    }

    unsafe extern "C" fn mock_external_cb(
        context: *mut c_void,
        argc: i32,
        argv: *const *const c_char,
        cwd: *const c_char,
        stdin_utf8: *const c_char,
        out_stdout_utf8: *mut *mut c_char,
        out_stderr_utf8: *mut *mut c_char,
    ) -> i32 {
        let tag = if context.is_null() {
            "none".to_string()
        } else {
            unsafe { CStr::from_ptr(context.cast()) }
                .to_string_lossy()
                .into_owned()
        };
        let mut args = Vec::new();
        for i in 0..(argc as usize) {
            let p = unsafe { *argv.add(i) };
            args.push(unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned());
        }
        let cwd_s = unsafe { CStr::from_ptr(cwd) }.to_string_lossy();
        let stdin_s = if stdin_utf8.is_null() {
            String::new()
        } else {
            unsafe { CStr::from_ptr(stdin_utf8) }
                .to_string_lossy()
                .into_owned()
        };
        let out_msg = format!(
            "ctx={tag};args={};cwd={cwd_s};stdin={stdin_s}",
            args.join(",")
        );
        let out_cstr = CString::new(out_msg).unwrap();
        unsafe {
            *out_stdout_utf8 = vibearbor_shell_alloc_string(out_cstr.as_ptr());
            *out_stderr_utf8 = ptr::null_mut();
        }
        0
    }

    #[test]
    fn external_callback_delegation_and_stdin_piping() {
        let tmp = TempDir::new("ext-cb");
        let ctx_cstr = CString::new("swift-bridge").unwrap();
        let h = create_shell(
            &tmp.path,
            None,
            Some(mock_external_cb),
            ctx_cstr.as_ptr().cast_mut().cast(),
        );

        let r1 = eval_c(h, "git status --short");
        assert_eq!(r1.exit_code, 0);
        assert!(r1
            .stdout
            .contains("ctx=swift-bridge;args=git,status,--short;"));
        assert!(r1.stdout.contains(&format!("cwd={}", tmp.path.display())));

        let r2 = eval_c(h, "echo piped-data | varbor apply");
        assert_eq!(r2.exit_code, 0);
        assert!(r2.stdout.contains("args=varbor,apply"));
        assert!(r2.stdout.contains("stdin=piped-data\n"));

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn interrupt_and_zero_forbidden_process_apis() {
        let tmp = TempDir::new("interrupt");
        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // Set interrupt flag directly on the handle and verify next stage / eval behavior
        let handle_ref = unsafe { &*h };
        handle_ref.interrupt_flag.store(true, Ordering::SeqCst);
        // `vibearbor_shell_eval` clears interrupt_flag at start, so eval succeeds cleanly:
        let ok_res = eval_c(h, "echo recovered");
        assert_eq!(ok_res.exit_code, 0);
        assert_eq!(ok_res.stdout, "recovered\n");

        // Concurrent interrupt test: call vibearbor_shell_interrupt while eval runs a pipeline
        unsafe { vibearbor_shell_interrupt(h) };
        assert!(handle_ref.interrupt_flag.load(Ordering::SeqCst));

        // Direct eval_script with interrupt_flag already set aborts with 130
        let flag = AtomicBool::new(true);
        let mut session = handle_ref.session.lock().unwrap().clone();
        let interrupted = eval_script(&mut session, "echo a | cat", &flag);
        assert_eq!(interrupted.exit_code, 130);
        assert!(interrupted.stderr.contains("Interrupted"));

        unsafe { vibearbor_shell_destroy(h) };

        // Static source scan ensuring zero forbidden process spawning / App Store APIs in src/.
        let src_dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
        let forbidden = [
            concat!("std::process", "::Command"),
            concat!("posix_", "spawn"),
            concat!("posix_", "spawnp"),
            concat!("exec", "ve("),
            concat!("exec", "vp("),
            concat!("exec", "l("),
            concat!("exec", "le("),
            concat!("exec", "lp("),
            concat!("exec", "v("),
            concat!("libc::", "fork"),
            concat!("fo", "rk("),
            concat!("stat", "fs"),
            concat!("stat", "vfs"),
            concat!("po", "pen"),
            concat!("sys", "tem("),
            concat!("dl", "open"),
            concat!("dl", "sym"),
            concat!("mpro", "tect"),
        ];
        for entry in fs::read_dir(&src_dir).unwrap() {
            let path = entry.unwrap().path();
            if path.extension().and_then(|e| e.to_str()) == Some("rs") {
                let text = fs::read_to_string(&path).unwrap();
                for needle in &forbidden {
                    assert!(
                        !text.contains(needle),
                        "forbidden API '{needle}' found in {}",
                        path.display()
                    );
                }
            }
        }
    }

    #[test]
    fn coreutils_filesystem_quoting_and_jq_collections() {
        let tmp = TempDir::new("coreutils");
        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // mkdir -p, touch, cp -r, mv, ls -a, find, rm -rf
        let fs_res = eval_c(
            h,
            "mkdir -p a/b && touch a/b/one.rs a/b/two.txt && cp -r a a_copy && mv a_copy/b/two.txt a_copy/b/moved.txt && find a_copy -type f -name '*.txt'",
        );
        assert_eq!(fs_res.exit_code, 0);
        assert_eq!(fs_res.stdout.trim(), "a_copy/b/moved.txt");

        let ls_res = eval_c(h, "ls -1 a/b");
        assert_eq!(ls_res.exit_code, 0);
        assert_eq!(ls_res.stdout, "one.rs\ntwo.txt\n");

        let rm_res = eval_c(h, "rm -rf a_copy && ls a_copy 2>/dev/null");
        assert_ne!(rm_res.exit_code, 0);

        // head -n, tail -n, export, unset, which, uname, date
        let text_res = eval_c(
            h,
            "printf \"1\n2\n3\n4\n5\n\" > nums.txt && head -n 2 nums.txt && tail -n 2 nums.txt",
        );
        assert_eq!(text_res.exit_code, 0);
        assert_eq!(text_res.stdout, "1\n2\n4\n5\n");

        let env_res = eval_c(
            h,
            "export K=v1 && echo '$K' \"$K\" # trailing comment\nunset K && echo \"K=$K\"",
        );
        assert_eq!(env_res.exit_code, 0);
        assert_eq!(env_res.stdout, "$K v1\nK=\n");

        let sys_res = eval_c(
            h,
            "which rg git unknown_xyz 2>/dev/null; uname -m; date -u +%Y",
        );
        assert_eq!(sys_res.exit_code, 0);
        assert!(sys_res.stdout.contains("rg: shell built-in command"));
        assert!(sys_res.stdout.contains("/usr/local/bin/git"));
        assert!(sys_res.stdout.contains("arm64"));

        // jq array indexing, iteration, keys, length
        let jq_res = eval_c(
            h,
            r#"echo '{"items":[{"id":1},{"id":2}]}' | jq -r '.items | .[] | .id'; echo '{"b":1,"a":2}' | jq -c 'keys'; echo '[10,20,30]' | jq 'length'"#,
        );
        assert_eq!(jq_res.exit_code, 0);
        assert_eq!(jq_res.stdout, "1\n2\n[\"a\",\"b\"]\n3\n");

        // rg -g glob filter & -F fixed string
        let rg_res = eval_c(h, "echo 'a.b' > a/b/one.rs && rg -F -g '*.rs' 'a.b' a");
        assert_eq!(rg_res.exit_code, 0);
        assert!(rg_res.stdout.contains("a/b/one.rs:1:a.b"));

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn sandbox_confinement_protects_outside_and_internal_db() {
        let tmp = TempDir::new("sandbox");
        let internal = tmp.path.join("VibeArborInternal.noindex");
        let db_dir = internal.join("db");
        let repos_dir = internal.join("repos").join("app");
        let worktrees_dir = internal.join("worktrees").join("wt1");
        let tmp_dir = internal.join("tmp");
        let bun_dir = internal.join("bun");

        std::fs::create_dir_all(&db_dir).unwrap();
        std::fs::create_dir_all(&repos_dir).unwrap();
        std::fs::create_dir_all(&worktrees_dir).unwrap();
        std::fs::create_dir_all(&tmp_dir).unwrap();
        std::fs::create_dir_all(&bun_dir).unwrap();

        std::fs::write(db_dir.join("ssh-keys.json"), r#"{"secret":"PRIVATE_KEY"}"#).unwrap();
        std::fs::write(
            db_dir.join("forge-accounts.json"),
            r#"{"token":"SECRET_TOKEN"}"#,
        )
        .unwrap();
        std::fs::write(repos_dir.join("README.md"), "VibeArbor repo content\n").unwrap();

        // Derived sandbox root from VibeArborInternal.noindex parent (`tmp.path`),
        // starting inside `VibeArborInternal.noindex/repos/app`.
        let h = create_shell(&repos_dir, None, None, ptr::null_mut());

        // 1. Reading/writing inside repos/, worktrees/, tmp/, bun/ works, including non-existent targets.
        let ok_create = eval_c(
            h,
            "touch newfile.txt && echo hello > ../../tmp/note.txt && cat ../../tmp/note.txt",
        );
        assert_eq!(ok_create.exit_code, 0);
        assert_eq!(ok_create.stdout, "hello\n");

        let ok_wt = eval_c(h, "cd ../../worktrees/wt1 && pwd");
        assert_eq!(ok_wt.exit_code, 0);
        assert_eq!(ok_wt.cwd, worktrees_dir.to_string_lossy());

        // 2. Escaping above sandbox root is blocked for cd, cat, redirection, touch.
        let esc_cd = eval_c(h, "cd ../../../..");
        assert_eq!(esc_cd.exit_code, 1);
        assert!(esc_cd
            .stderr
            .contains("Access denied: path outside VibeArbor sandbox"));

        let esc_cat = eval_c(h, "cat /etc/hosts");
        assert_eq!(esc_cat.exit_code, 1);
        assert!(esc_cat
            .stderr
            .contains("Access denied: path outside VibeArbor sandbox"));

        let esc_redir = eval_c(h, "echo pwn > ../../../../outside.txt");
        assert_eq!(esc_redir.exit_code, 1);
        assert!(esc_redir
            .stderr
            .contains("Access denied: path outside VibeArbor sandbox"));

        // 3. Protected internal database directory cannot be deleted, read, or written.
        let rm_db = eval_c(h, "rm -rf ../../db/ssh-keys.json");
        assert_eq!(rm_db.exit_code, 1);
        assert!(rm_db
            .stderr
            .contains("Access denied: protected internal database directory"));
        assert!(db_dir.join("ssh-keys.json").exists());

        let cat_db = eval_c(h, "cat ../../db/forge-accounts.json");
        assert_eq!(cat_db.exit_code, 1);
        assert!(cat_db
            .stderr
            .contains("Access denied: protected internal database directory"));

        let write_db = eval_c(h, "echo x > ../../db/new.json");
        assert_eq!(write_db.exit_code, 1);
        assert!(write_db
            .stderr
            .contains("Access denied: protected internal database directory"));

        // 4. `rg` stays inside sandbox and skips `VibeArborInternal.noindex/db` even from root.
        let rg_escape = eval_c(h, "rg root ../../../..");
        assert_eq!(rg_escape.exit_code, 2);
        assert!(rg_escape
            .stderr
            .contains("Access denied: path outside VibeArbor sandbox"));

        let rg_from_root = eval_c(h, "cd ../../.. && rg PRIVATE_KEY");
        assert_eq!(rg_from_root.exit_code, 1);
        assert_eq!(rg_from_root.stdout, "");

        unsafe { vibearbor_shell_destroy(h) };

        // 5. Explicit VIBEARBOR_SANDBOX_ROOT confines `cd ..` to that exact directory.
        let env_json = format!(
            r#"{{"VIBEARBOR_SANDBOX_ROOT":"{}"}}"#,
            repos_dir.to_string_lossy()
        );
        let h_explicit = create_shell(&repos_dir, Some(&env_json), None, ptr::null_mut());
        let cd_up = eval_c(h_explicit, "cd ..");
        assert_eq!(cd_up.exit_code, 1);
        assert!(cd_up
            .stderr
            .contains("Access denied: path outside VibeArbor sandbox"));
        unsafe { vibearbor_shell_destroy(h_explicit) };

        // 6. vibearbor_shell_alloc_string null-safety & manual free round-trip.
        assert!(unsafe { vibearbor_shell_alloc_string(ptr::null()) }.is_null());
        let sample = CString::new("allocated-via-ffi").unwrap();
        let alloc_ptr = unsafe { vibearbor_shell_alloc_string(sample.as_ptr()) };
        assert!(!alloc_ptr.is_null());
        assert_eq!(
            unsafe { CStr::from_ptr(alloc_ptr) }.to_str().unwrap(),
            "allocated-via-ffi"
        );
        unsafe { vibearbor_shell_free_string(alloc_ptr) };
    }

    static RTK_TEST_MUTEX: Mutex<()> = Mutex::new(());

    #[test]
    fn curl_is_in_external_delegated_cmds_and_delegates() {
        assert!(builtins::EXTERNAL_DELEGATED_CMDS.contains(&"curl"));
        assert!(builtins::is_external_delegated("curl"));

        let tmp = TempDir::new("curl-delegate");
        let ctx_cstr = CString::new("urlsession-slot").unwrap();
        let h = create_shell(
            &tmp.path,
            None,
            Some(mock_external_cb),
            ctx_cstr.as_ptr().cast_mut().cast(),
        );

        let which_res = eval_c(h, "which curl");
        assert_eq!(which_res.exit_code, 0);
        assert_eq!(which_res.stdout.trim(), "/usr/local/bin/curl");

        let curl_res = eval_c(h, "curl -s https://example.com");
        assert_eq!(curl_res.exit_code, 0);
        assert!(curl_res
            .stdout
            .contains("ctx=urlsession-slot;args=curl,-s,https://example.com;"));

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn m15_js_toolchain_cmds_are_in_external_delegated_cmds() {
        const M15_CMDS: &[&str] = &[
            "npm",
            "pnpm",
            "pnpx",
            "vite",
            "vitest",
            "jest",
            "eslint",
            "biome",
            "prettier",
            "tsc",
            "rollup",
            "rolldown",
        ];

        let tmp = TempDir::new("m15-delegate");
        let ctx_cstr = CString::new("bun-worker").unwrap();
        let h = create_shell(
            &tmp.path,
            None,
            Some(mock_external_cb),
            ctx_cstr.as_ptr().cast_mut().cast(),
        );

        for &cmd in M15_CMDS {
            assert!(
                builtins::EXTERNAL_DELEGATED_CMDS.contains(&cmd),
                "{cmd} missing from EXTERNAL_DELEGATED_CMDS"
            );
            assert!(
                builtins::is_external_delegated(cmd),
                "is_external_delegated({cmd}) should be true"
            );

            let which_res = eval_c(h, &format!("which {cmd}"));
            assert_eq!(which_res.exit_code, 0, "which {cmd} failed");
            assert_eq!(which_res.stdout.trim(), format!("/usr/local/bin/{cmd}"));

            let eval_res = eval_c(h, &format!("{cmd} --version"));
            assert_eq!(eval_res.exit_code, 0, "{cmd} --version failed");
            assert!(
                eval_res
                    .stdout
                    .contains(&format!("ctx=bun-worker;args={cmd},--version;")),
                "unexpected delegation output for {cmd}: {}",
                eval_res.stdout
            );
        }

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn rtk_builtins_status_gain_on_off_reset() {
        let _guard = RTK_TEST_MUTEX.lock().unwrap_or_else(|e| e.into_inner());
        let tmp = TempDir::new("rtk-builtins");
        let stats_file = tmp.path.join("rtk-stats.json");
        let c_stats_path = CString::new(stats_file.to_string_lossy().as_ref()).unwrap();
        unsafe { vibearbor_shell_rtk_set_stats_path(c_stats_path.as_ptr()) };

        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        let reset_res = eval_c(h, "rtk reset");
        assert_eq!(reset_res.exit_code, 0);
        assert!(reset_res.stdout.contains("RTK: stats reset"));

        let on_res = eval_c(h, "rtk on");
        assert_eq!(on_res.exit_code, 0);
        assert!(on_res.stdout.contains("RTK: enabled"));

        // Feed a noisy command via FFI compressor so stats are populated.
        let noisy_test = (0..20)
            .map(|i| format!("(pass) suite > case {i} [0.1ms]\n"))
            .collect::<String>()
            + "20 pass\n0 fail\n";
        let c_cmd = CString::new("bun test").unwrap();
        let c_out = CString::new(noisy_test).unwrap();
        let json_ptr = unsafe {
            vibearbor_shell_rtk_compress(c_cmd.as_ptr(), c_out.as_ptr(), 0, 0)
        };
        assert!(!json_ptr.is_null());
        unsafe { vibearbor_shell_free_string(json_ptr) };

        // `rtk` (default -> status) and `rtk status` must NOT mutate stats.
        let status_default = eval_c(h, "rtk");
        assert_eq!(status_default.exit_code, 0);
        assert!(status_default.stdout.contains("RTK: enabled"));
        assert!(status_default.stdout.contains("Commands filtered: 1"));
        assert!(status_default.stdout.contains("Savings:"));

        let status_explicit = eval_c(h, "rtk status");
        assert_eq!(status_explicit.exit_code, 0);
        assert!(status_explicit.stdout.contains("Commands filtered: 1"));

        let gain_res = eval_c(h, "rtk gain");
        assert_eq!(gain_res.exit_code, 0);
        assert!(gain_res.stdout.contains("RTK Token Savings Breakdown"));
        for family in ["git", "test", "install", "lint", "search", "other"] {
            assert!(gain_res.stdout.contains(family));
        }
        assert!(gain_res.stdout.contains("Total"));

        let off_res = eval_c(h, "rtk off");
        assert_eq!(off_res.exit_code, 0);
        assert!(off_res.stdout.contains("RTK: disabled"));
        assert_eq!(vibearbor_shell_rtk_is_enabled(), 0);

        let status_off = eval_c(h, "rtk status");
        assert!(status_off.stdout.contains("RTK: disabled"));
        assert!(status_off.stdout.contains("Commands filtered: 1"));

        // Restore default enabled=true, clean reset, and clear host stats path.
        let _ = eval_c(h, "rtk on && rtk reset");
        assert_eq!(vibearbor_shell_rtk_is_enabled(), 1);
        assert!(stats_file.exists());

        unsafe {
            vibearbor_shell_rtk_set_stats_path(ptr::null());
            vibearbor_shell_destroy(h);
        }
    }

    #[test]
    fn rtk_ignores_shell_env_stats_path_and_loads_trusted_ffi_path() {
        let _guard = RTK_TEST_MUTEX.lock().unwrap_or_else(|e| e.into_inner());
        let tmp = TempDir::new("rtk-sandbox-path");
        let trusted_path = tmp.path.join("trusted").join("rtk-stats.json");
        let evil_path = tmp.path.join("evil.json");
        let evil_env_path = std::env::temp_dir().join(format!(
            "vibearbor-evil-rtk-{}.json",
            std::process::id()
        ));
        let _ = fs::remove_file(&evil_env_path);

        // Pre-seed trusted stats file and verify FFI setter loads it.
        fs::create_dir_all(trusted_path.parent().unwrap()).unwrap();
        fs::write(
            &trusted_path,
            r#"{"commandsFiltered":7,"rawChars":700,"compressedChars":140,"estimatedTokensSaved":140}"#,
        )
        .unwrap();

        let c_trusted = CString::new(trusted_path.to_string_lossy().as_ref()).unwrap();
        unsafe { vibearbor_shell_rtk_set_stats_path(c_trusted.as_ptr()) };

        let h = create_shell(&tmp.path, None, None, ptr::null_mut());
        let status_before = eval_c(h, "rtk status");
        assert!(status_before.stdout.contains("Commands filtered: 7"));

        // Shell script attempting to hijack VIBEARBOR_RTK_STATS_PATH must NOT write outside trusted path.
        let hijack_cmd = format!(
            "export VIBEARBOR_RTK_STATS_PATH='{}'; rtk reset; export VIBEARBOR_RTK_STATS_PATH='{}'; rtk reset",
            evil_env_path.display(),
            evil_path.display()
        );
        let reset_res = eval_c(h, &hijack_cmd);
        assert_eq!(reset_res.exit_code, 0);
        assert!(!evil_env_path.exists());
        assert!(!evil_path.exists());
        assert!(trusted_path.exists());

        let reloaded_text = fs::read_to_string(&trusted_path).unwrap();
        let reloaded_json: serde_json::Value = serde_json::from_str(&reloaded_text).unwrap();
        assert_eq!(reloaded_json["commandsFiltered"], 0);

        // Empty string or NULL clears the host stats path safely.
        let empty = CString::new("").unwrap();
        unsafe {
            vibearbor_shell_rtk_set_stats_path(empty.as_ptr());
            vibearbor_shell_rtk_set_stats_path(ptr::null());
            vibearbor_shell_destroy(h);
        }
        let _ = fs::remove_file(&evil_env_path);
    }

    #[test]
    fn rtk_ffi_roundtrip_and_force_enable() {
        let _guard = RTK_TEST_MUTEX.lock().unwrap_or_else(|e| e.into_inner());
        rtk::reset_stats(None);
        vibearbor_shell_rtk_set_enabled(1);
        assert_eq!(vibearbor_shell_rtk_is_enabled(), 1);

        let mut git_raw = String::from("On branch main\nUntracked files:\n");
        for i in 0..35 {
            git_raw.push_str(&format!("  file_{i}.txt\n"));
        }
        let c_cmd = CString::new("git status").unwrap();
        let c_out = CString::new(git_raw.clone()).unwrap();

        let comp_ptr =
            unsafe { vibearbor_shell_rtk_compress(c_cmd.as_ptr(), c_out.as_ptr(), 0, 0) };
        assert!(!comp_ptr.is_null());
        let comp_json = unsafe { CStr::from_ptr(comp_ptr) }
            .to_str()
            .unwrap()
            .to_owned();
        unsafe { vibearbor_shell_free_string(comp_ptr) };

        let parsed: serde_json::Value = serde_json::from_str(&comp_json).unwrap();
        assert_eq!(parsed["applied"], true);
        assert_eq!(parsed["rule"], "git-status");
        assert!(parsed["compressedChars"].as_u64().unwrap() < parsed["rawChars"].as_u64().unwrap());
        assert!(parsed["estimatedTokensSaved"].as_u64().unwrap() > 0);
        assert!(parsed["output"].as_str().unwrap().contains("... (+10 more)"));

        // Disable globally: force_enable=0 passes through untouched; force_enable=1 compresses.
        vibearbor_shell_rtk_set_enabled(0);
        assert_eq!(vibearbor_shell_rtk_is_enabled(), 0);

        let passthrough_ptr =
            unsafe { vibearbor_shell_rtk_compress(c_cmd.as_ptr(), c_out.as_ptr(), 0, 0) };
        let pt_json = unsafe { CStr::from_ptr(passthrough_ptr) }
            .to_str()
            .unwrap()
            .to_owned();
        unsafe { vibearbor_shell_free_string(passthrough_ptr) };
        let pt_parsed: serde_json::Value = serde_json::from_str(&pt_json).unwrap();
        assert_eq!(pt_parsed["applied"], false);
        assert_eq!(pt_parsed["rule"], "disabled");
        assert_eq!(pt_parsed["output"], git_raw);

        let forced_ptr =
            unsafe { vibearbor_shell_rtk_compress(c_cmd.as_ptr(), c_out.as_ptr(), 0, 1) };
        let forced_json = unsafe { CStr::from_ptr(forced_ptr) }
            .to_str()
            .unwrap()
            .to_owned();
        unsafe { vibearbor_shell_free_string(forced_ptr) };
        let forced_parsed: serde_json::Value = serde_json::from_str(&forced_json).unwrap();
        assert_eq!(forced_parsed["applied"], true);
        assert_eq!(forced_parsed["rule"], "git-status");

        // Null pointer safety on compress.
        let null_ptr = unsafe { vibearbor_shell_rtk_compress(ptr::null(), ptr::null(), 0, 1) };
        assert!(!null_ptr.is_null());
        unsafe { vibearbor_shell_free_string(null_ptr) };

        // Stats JSON snapshot.
        let stats_ptr = vibearbor_shell_rtk_stats_json();
        assert!(!stats_ptr.is_null());
        let stats_str = unsafe { CStr::from_ptr(stats_ptr) }
            .to_str()
            .unwrap()
            .to_owned();
        unsafe { vibearbor_shell_free_string(stats_ptr) };
        let stats_val: serde_json::Value = serde_json::from_str(&stats_str).unwrap();
        assert_eq!(stats_val["commandsFiltered"], 3);
        assert_eq!(stats_val["categories"]["git"]["commands"], 2);
        assert_eq!(stats_val["categories"]["other"]["commands"], 1);

        vibearbor_shell_rtk_set_enabled(1);
        rtk::reset_stats(None);
    }

    struct StreamTestState {
        handle: *const VibeArborShellHandle,
        observed_allows: Vec<u8>,
    }

    unsafe extern "C" fn stream_probe_external_cb(
        context: *mut c_void,
        argc: i32,
        argv: *const *const c_char,
        _cwd: *const c_char,
        _stdin_utf8: *const c_char,
        out_stdout_utf8: *mut *mut c_char,
        out_stderr_utf8: *mut *mut c_char,
    ) -> i32 {
        let state = unsafe { &mut *context.cast::<StreamTestState>() };
        let allowed = unsafe { vibearbor_shell_external_allows_streaming(state.handle) };
        state.observed_allows.push(allowed);

        let mut args = Vec::new();
        for i in 0..(argc as usize) {
            let p = unsafe { *argv.add(i) };
            args.push(unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned());
        }

        let out_str = CString::new(format!("out:foo:{}\nout:bar\n", args.join(" "))).unwrap();
        let err_str = CString::new("err:warn\n").unwrap();
        unsafe {
            *out_stdout_utf8 = vibearbor_shell_alloc_string(out_str.as_ptr());
            *out_stderr_utf8 = vibearbor_shell_alloc_string(err_str.as_ptr());
        }
        0
    }

    #[test]
    fn external_allows_streaming_respects_redirections_and_pipelines() {
        assert_eq!(
            unsafe { vibearbor_shell_external_allows_streaming(ptr::null()) },
            0
        );

        let tmp = TempDir::new("ext-live-stream");
        let mut state = Box::new(StreamTestState {
            handle: ptr::null(),
            observed_allows: Vec::new(),
        });
        let ctx_ptr: *mut c_void = (&mut *state as *mut StreamTestState).cast();
        let h = create_shell(
            &tmp.path,
            None,
            Some(stream_probe_external_cb),
            ctx_ptr,
        );
        state.handle = h;
        assert_eq!(unsafe { vibearbor_shell_external_allows_streaming(h) }, 0);

        let mut run_and_take_allows = |cmd: &str| -> (OwnedEval, Vec<u8>) {
            state.observed_allows.clear();
            let res = eval_c(h, cmd);
            assert_eq!(
                unsafe { vibearbor_shell_external_allows_streaming(h) },
                0,
                "flag must reset to 0 after eval for `{cmd}`"
            );
            let allows = std::mem::take(&mut state.observed_allows);
            (res, allows)
        };

        // 1. Plain external command -> allows streaming (1)
        let (r_plain, allows) = run_and_take_allows("bun run test");
        assert_eq!(r_plain.exit_code, 0);
        assert_eq!(allows, vec![1]);
        assert!(r_plain.stdout.contains("out:foo:bun run test"));
        assert_eq!(r_plain.stderr, "err:warn\n");

        // 2. Quoted `>` argument -> allows streaming (1)
        let (r_quoted, allows) = run_and_take_allows(r#"bun run test -t "a > b""#);
        assert_eq!(r_quoted.exit_code, 0);
        assert_eq!(allows, vec![1]);
        assert!(r_quoted.stdout.contains("a > b"));

        // 3. Prior command redirected in `&&` list -> second command still allows streaming (1)
        let (r_seq, allows) = run_and_take_allows("echo hi > tmp.txt && bun run test");
        assert_eq!(r_seq.exit_code, 0);
        assert_eq!(allows, vec![1]);
        assert_eq!(fs::read_to_string(tmp.path.join("tmp.txt")).unwrap(), "hi\n");

        // 4. `>` file redirection -> streaming disabled (0), stdout written to out.txt
        let (r_trunc, allows) = run_and_take_allows("bun run test > out.txt");
        assert_eq!(r_trunc.exit_code, 0);
        assert_eq!(allows, vec![0]);
        assert_eq!(r_trunc.stdout, "");
        assert_eq!(r_trunc.stderr, "err:warn\n");
        let out_first = fs::read_to_string(tmp.path.join("out.txt")).unwrap();
        assert_eq!(out_first, "out:foo:bun run test\nout:bar\n");

        // 5. `>>` append redirection -> streaming disabled (0), stdout appended to out.txt
        let (r_append, allows) = run_and_take_allows("bun run test >> out.txt");
        assert_eq!(r_append.exit_code, 0);
        assert_eq!(allows, vec![0]);
        assert_eq!(r_append.stdout, "");
        assert_eq!(
            fs::read_to_string(tmp.path.join("out.txt")).unwrap(),
            format!("{out_first}{out_first}")
        );

        // 6. `> out.txt 2>&1` and `&> out.txt` -> streaming disabled (0), both stdout & stderr written to out.txt
        let (r_dup, allows) = run_and_take_allows("bun run test > out.txt 2>&1");
        assert_eq!(r_dup.exit_code, 0);
        assert_eq!(allows, vec![0]);
        assert_eq!(r_dup.stdout, "");
        assert_eq!(r_dup.stderr, "");
        assert_eq!(
            fs::read_to_string(tmp.path.join("out.txt")).unwrap(),
            "out:foo:bun run test\nout:bar\nerr:warn\n"
        );

        let (r_both, allows) = run_and_take_allows("bun run test &> out_both.txt");
        assert_eq!(r_both.exit_code, 0);
        assert_eq!(allows, vec![0]);
        assert_eq!(r_both.stdout, "");
        assert_eq!(r_both.stderr, "");
        assert_eq!(
            fs::read_to_string(tmp.path.join("out_both.txt")).unwrap(),
            "out:foo:bun run test\nout:bar\nerr:warn\n"
        );

        // 7. `2> err.txt` -> streaming disabled (0), stderr written to err.txt
        let (r_err, allows) = run_and_take_allows("bun run test 2> err.txt");
        assert_eq!(r_err.exit_code, 0);
        assert_eq!(allows, vec![0]);
        assert_eq!(r_err.stdout, "out:foo:bun run test\nout:bar\n");
        assert_eq!(r_err.stderr, "");
        assert_eq!(fs::read_to_string(tmp.path.join("err.txt")).unwrap(), "err:warn\n");

        // 8. `> /dev/null` -> streaming disabled (0), stdout discarded
        let (r_null, allows) = run_and_take_allows("bun run test > /dev/null");
        assert_eq!(r_null.exit_code, 0);
        assert_eq!(allows, vec![0]);
        assert_eq!(r_null.stdout, "");
        assert_eq!(r_null.stderr, "err:warn\n");

        // 9. Pipelines (`| grep foo` and `2>&1 | tail -1`) -> streaming disabled (0), piped cleanly
        let (r_pipe, allows) = run_and_take_allows("bun run test | grep foo");
        assert_eq!(r_pipe.exit_code, 0);
        assert_eq!(allows, vec![0]);
        assert_eq!(r_pipe.stdout, "out:foo:bun run test\n");
        assert_eq!(r_pipe.stderr, "err:warn\n");

        let (r_pipe_both, allows) = run_and_take_allows("bun run test 2>&1 | tail -1");
        assert_eq!(r_pipe_both.exit_code, 0);
        assert_eq!(allows, vec![0]);
        assert_eq!(r_pipe_both.stdout, "err:warn\n");
        assert_eq!(r_pipe_both.stderr, "");

        // 10. Subshell redirection `(bun run test) > sub.txt` -> streaming disabled (0), written to sub.txt
        let (r_sub, allows) = run_and_take_allows("(bun run test) > sub.txt");
        assert_eq!(r_sub.exit_code, 0);
        assert_eq!(allows, vec![0]);
        assert_eq!(r_sub.stdout, "");
        assert_eq!(r_sub.stderr, "err:warn\n");
        assert_eq!(
            fs::read_to_string(tmp.path.join("sub.txt")).unwrap(),
            "out:foo:bun run test\nout:bar\n"
        );

        unsafe { vibearbor_shell_destroy(h) };
    }

    struct OwnedEvalEx {
        exit_code: i32,
        stdout: String,
        stderr: String,
        pager_json: Option<serde_json::Value>,
    }

    fn eval_ex_c(
        handle: *mut VibeArborShellHandle,
        cmd: &str,
        is_tty: bool,
        term_cols: u16,
        term_rows: u16,
    ) -> OwnedEvalEx {
        let c_cmd = CString::new(cmd).unwrap();
        let res = unsafe {
            vibearbor_shell_eval_ex(
                handle,
                c_cmd.as_ptr(),
                u8::from(is_tty),
                term_cols,
                term_rows,
            )
        };
        let stdout = if res.stdout_utf8.is_null() {
            String::new()
        } else {
            unsafe { CStr::from_ptr(res.stdout_utf8) }
                .to_string_lossy()
                .into_owned()
        };
        let stderr = if res.stderr_utf8.is_null() {
            String::new()
        } else {
            unsafe { CStr::from_ptr(res.stderr_utf8) }
                .to_string_lossy()
                .into_owned()
        };
        let pager_json = if res.pager_json_utf8.is_null() {
            None
        } else {
            let s = unsafe { CStr::from_ptr(res.pager_json_utf8) }
                .to_string_lossy()
                .into_owned();
            Some(serde_json::from_str(&s).expect("valid pager json"))
        };
        let exit_code = res.exit_code;
        unsafe { vibearbor_shell_eval_result_ex_free(res) };
        OwnedEvalEx {
            exit_code,
            stdout,
            stderr,
            pager_json,
        }
    }

    #[test]
    fn less_and_more_builtin_paging_and_passthrough() {
        let tmp = TempDir::new("pager-builtin");
        fs::write(tmp.path.join("notes.txt"), "alpha\nbeta\ngamma needle\n").unwrap();
        fs::create_dir_all(tmp.path.join("subdir")).unwrap();

        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // `which` and `help` include `less` and `more`
        let w = eval_c(h, "which less more");
        assert_eq!(w.exit_code, 0);
        assert!(w.stdout.contains("less: shell built-in command"));
        assert!(w.stdout.contains("more: shell built-in command"));

        let help = eval_c(h, "help");
        assert_eq!(help.exit_code, 0);
        assert!(help.stdout.contains("less"));
        assert!(help.stdout.contains("more"));

        // TTY: `less notes.txt`
        let r1 = eval_ex_c(h, "less notes.txt", true, 100, 30);
        assert_eq!(r1.exit_code, 0);
        assert_eq!(r1.stdout, "");
        let p1 = r1.pager_json.expect("pager_json expected");
        assert_eq!(p1["content"], "alpha\nbeta\ngamma needle\n");
        assert_eq!(p1["title"], "notes.txt");
        assert_eq!(p1["quitIfOneScreen"], false);
        assert_eq!(p1["rawControlChars"], true);

        // TTY: flags `-N -S -i +10`
        let r2 = eval_ex_c(h, "less -N -S -i +10 notes.txt", true, 100, 30);
        assert_eq!(r2.exit_code, 0);
        let p2 = r2.pager_json.expect("pager_json expected");
        assert_eq!(p2["showLineNumbers"], true);
        assert_eq!(p2["chopLongLines"], true);
        assert_eq!(p2["smartCase"], true);
        assert_eq!(p2["initialLine"], 10);

        // TTY: +G and +/needle
        let r_end = eval_ex_c(h, "less +G notes.txt", true, 80, 24);
        assert_eq!(r_end.pager_json.unwrap()["startAtEnd"], true);

        let r_search = eval_ex_c(h, "less +/needle notes.txt", true, 80, 24);
        assert_eq!(r_search.pager_json.unwrap()["initialSearch"], "needle");

        // TTY: piped stdin `cat notes.txt | less`
        let r_pipe_in = eval_ex_c(h, "cat notes.txt | less", true, 80, 24);
        assert_eq!(r_pipe_in.exit_code, 0);
        assert_eq!(r_pipe_in.stdout, "");
        let p_pipe = r_pipe_in.pager_json.expect("pager_json expected");
        assert_eq!(p_pipe["title"], "(stdin)");
        assert_eq!(p_pipe["content"], "alpha\nbeta\ngamma needle\n");

        // TTY: `more notes.txt`
        let r_more = eval_ex_c(h, "more notes.txt", true, 80, 24);
        assert_eq!(r_more.exit_code, 0);
        let p_more = r_more.pager_json.expect("pager_json expected");
        assert_eq!(p_more["quitIfOneScreen"], true);
        assert_eq!(p_more["quitAtEOF"], true);

        // Non-TTY / piped stdout / redirected stdout -> pass-through without pager
        let r_nontty = eval_ex_c(h, "less notes.txt", false, 80, 24);
        assert_eq!(r_nontty.exit_code, 0);
        assert_eq!(r_nontty.stdout, "alpha\nbeta\ngamma needle\n");
        assert!(r_nontty.pager_json.is_none());

        let r_piped_out = eval_ex_c(h, "less notes.txt | head -n 2", true, 80, 24);
        assert_eq!(r_piped_out.exit_code, 0);
        assert_eq!(r_piped_out.stdout, "alpha\nbeta\n");
        assert!(r_piped_out.pager_json.is_none());

        let r_redir = eval_ex_c(h, "less notes.txt > out.txt", true, 80, 24);
        assert_eq!(r_redir.exit_code, 0);
        assert_eq!(r_redir.stdout, "");
        assert!(r_redir.pager_json.is_none());
        assert_eq!(
            fs::read_to_string(tmp.path.join("out.txt")).unwrap(),
            "alpha\nbeta\ngamma needle\n"
        );

        // Error handling + --help / --version
        let r_bare = eval_ex_c(h, "less", true, 80, 24);
        assert_eq!(r_bare.exit_code, 1);
        assert!(r_bare.stderr.contains("Missing filename"));
        assert!(r_bare.pager_json.is_none());

        let r_missing = eval_ex_c(h, "less missing.txt", true, 80, 24);
        assert_eq!(r_missing.exit_code, 1);
        assert!(r_missing.pager_json.is_none());

        let r_dir = eval_ex_c(h, "less subdir", true, 80, 24);
        assert_eq!(r_dir.exit_code, 1);
        assert!(r_dir.stderr.contains("Is a directory"));
        assert!(r_dir.pager_json.is_none());

        let r_escape = eval_ex_c(h, "less ../../etc/passwd", true, 80, 24);
        assert_eq!(r_escape.exit_code, 1);
        assert!(r_escape.pager_json.is_none());

        let r_help = eval_ex_c(h, "less --help", true, 80, 24);
        assert_eq!(r_help.exit_code, 0);
        assert!(r_help.stdout.contains("Usage: less"));
        assert!(r_help.pager_json.is_none());

        let r_ver = eval_ex_c(h, "less --version", true, 80, 24);
        assert_eq!(r_ver.exit_code, 0);
        assert!(r_ver.stdout.contains("VibeArbor built-in pager"));
        assert!(!r_ver.stdout.contains("App Store"));
        assert!(r_ver.pager_json.is_none());

        // Huge +<line> saturates cleanly to i64::MAX so Swift `Int` decoding never overflows
        let r_huge = eval_ex_c(h, "less +99999999999999999999 notes.txt", true, 80, 24);
        assert_eq!(r_huge.exit_code, 0);
        let huge_line = r_huge.pager_json.unwrap()["initialLine"].as_u64().unwrap();
        assert!(huge_line <= i64::MAX as u64);
        assert_eq!(huge_line, i64::MAX as u64);

        unsafe { vibearbor_shell_destroy(h) };
    }

    struct PagerExtState {
        handle: *mut VibeArborShellHandle,
        observed_tty: Vec<u8>,
        observed_no_color: Vec<u8>,
        observed_cols: Vec<u16>,
        observed_policy: Vec<u8>,
        simulate_core_pager_less: bool,
    }

    unsafe extern "C" fn pager_probe_cb(
        context: *mut c_void,
        argc: i32,
        argv: *const *const c_char,
        _cwd: *const c_char,
        _stdin_utf8: *const c_char,
        out_stdout_utf8: *mut *mut c_char,
        out_stderr_utf8: *mut *mut c_char,
    ) -> i32 {
        let state = unsafe { &mut *(context as *mut PagerExtState) };
        state
            .observed_tty
            .push(unsafe { vibearbor_shell_external_stdout_is_tty(state.handle) });
        state
            .observed_no_color
            .push(unsafe { vibearbor_shell_external_no_color(state.handle) });
        state
            .observed_cols
            .push(unsafe { vibearbor_shell_external_term_cols(state.handle) });
        let policy = unsafe { vibearbor_shell_external_pager_policy(state.handle) };
        state.observed_policy.push(policy);

        let mut args = Vec::new();
        for i in 0..(argc as usize) {
            let p = unsafe { *argv.add(i) };
            args.push(unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned());
        }
        let should_page = match policy {
            0 | 1 => true,
            2 => false,
            3 => state.simulate_core_pager_less,
            _ => false,
        };
        if should_page {
            unsafe { vibearbor_shell_external_request_pager(state.handle) };
        }
        let msg = CString::new(format!("line1:{}\nline2\n", args.join(" "))).unwrap();
        unsafe {
            *out_stdout_utf8 = vibearbor_shell_alloc_string(msg.as_ptr());
            *out_stderr_utf8 = ptr::null_mut();
        }
        0
    }

    #[test]
    fn external_tty_and_git_auto_pager_handshake() {
        let tmp = TempDir::new("pager-ext");
        let mut state = Box::new(PagerExtState {
            handle: ptr::null_mut(),
            observed_tty: Vec::new(),
            observed_no_color: Vec::new(),
            observed_cols: Vec::new(),
            observed_policy: Vec::new(),
            simulate_core_pager_less: false,
        });
        let state_ptr: *mut PagerExtState = &mut *state;
        let h = create_shell(&tmp.path, None, Some(pager_probe_cb), state_ptr.cast());
        state.handle = h;

        // 1. Direct TTY git log triggers auto-pager (policy == 0)
        let r1 = eval_ex_c(h, "git -C . log -n 5", true, 120, 40);
        assert_eq!(r1.exit_code, 0);
        assert_eq!(r1.stdout, "");
        assert_eq!(state.observed_tty.last().copied(), Some(1));
        assert_eq!(state.observed_no_color.last().copied(), Some(0));
        assert_eq!(state.observed_cols.last().copied(), Some(120));
        assert_eq!(state.observed_policy.last().copied(), Some(0));
        let p1 = r1.pager_json.expect("git auto-pager JSON expected");
        assert_eq!(p1["title"], "git log");
        assert_eq!(p1["quitIfOneScreen"], true);
        assert_eq!(p1["rawControlChars"], true);
        assert!(p1["content"].as_str().unwrap().contains("line1:git -C . log -n 5"));

        // 2. Piped `git log | grep line1` -> stdout_is_tty == 0, no pager
        let r_pipe = eval_ex_c(h, "git log | grep line1", true, 120, 40);
        assert_eq!(r_pipe.exit_code, 0);
        assert_eq!(state.observed_tty.last().copied(), Some(0));
        assert!(r_pipe.pager_json.is_none());
        assert_eq!(r_pipe.stdout, "line1:git log\n");

        // 3. Redirected `git log > out.txt` -> stdout_is_tty == 0, no pager
        let r_redir = eval_ex_c(h, "git log > out.txt", true, 120, 40);
        assert_eq!(r_redir.exit_code, 0);
        assert_eq!(state.observed_tty.last().copied(), Some(0));
        assert!(r_redir.pager_json.is_none());

        // 4. `NO_COLOR=1 git log` sets no_color == 1
        let r_nc = eval_ex_c(h, "NO_COLOR=1 git log", true, 100, 30);
        assert_eq!(r_nc.exit_code, 0);
        assert_eq!(state.observed_no_color.last().copied(), Some(1));

        // 5. `GIT_PAGER=less` -> policy == 1, `GIT_PAGER=cat` -> policy == 2, `PAGER=cat` -> policy == 3
        let r_gp_less = eval_ex_c(h, "GIT_PAGER=less PAGER=cat git log", true, 100, 30);
        assert_eq!(r_gp_less.exit_code, 0);
        assert_eq!(state.observed_policy.last().copied(), Some(1));
        assert!(r_gp_less.pager_json.is_some());

        let r_gp = eval_ex_c(h, "GIT_PAGER=cat git log", true, 100, 30);
        assert_eq!(r_gp.exit_code, 0);
        assert_eq!(state.observed_policy.last().copied(), Some(2));
        assert!(r_gp.pager_json.is_none());
        assert!(r_gp.stdout.contains("line1:git log"));

        let r_p = eval_ex_c(h, "PAGER=cat git log", true, 100, 30);
        assert_eq!(r_p.exit_code, 0);
        assert_eq!(state.observed_policy.last().copied(), Some(3));
        assert!(r_p.pager_json.is_none());
        assert!(r_p.stdout.contains("line1:git log"));

        // 6. When core.pager=less wins over PAGER=cat (policy == 3 + request_pager), shell honors request
        state.simulate_core_pager_less = true;
        let r_p_override = eval_ex_c(h, "PAGER=cat git log", true, 100, 30);
        assert_eq!(r_p_override.exit_code, 0);
        assert_eq!(state.observed_policy.last().copied(), Some(3));
        assert!(r_p_override.pager_json.is_some());

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn phase3_ls_pipe_flags_and_tty_vs_piped() {
        let tmp = TempDir::new("p3-ls");
        fs::write(tmp.path.join("a.txt"), "hello\n").unwrap();
        fs::write(tmp.path.join("b.txt"), "hello world 12345\n").unwrap();
        fs::create_dir_all(tmp.path.join("sub")).unwrap();
        fs::write(tmp.path.join("sub/inner.txt"), "x").unwrap();

        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // Piped `ls | wc -l` gives exact count (not 1)
        let r_pipe = eval_ex_c(h, "ls | wc -l", true, 80, 24);
        assert_eq!(r_pipe.exit_code, 0);
        assert_eq!(r_pipe.stdout.trim(), "3");

        // TTY `ls` joins with "  ", -1 forces one per line, -C forces multi-column
        let r_tty = eval_ex_c(h, "ls", true, 80, 24);
        assert_eq!(r_tty.exit_code, 0);
        assert_eq!(r_tty.stdout, "a.txt  b.txt  sub\n");

        let r_c = eval_ex_c(h, "ls -C", false, 80, 24);
        assert_eq!(r_c.stdout, "a.txt  b.txt  sub\n");

        let r_1 = eval_ex_c(h, "ls -1", true, 80, 24);
        assert_eq!(r_1.stdout, "a.txt\nb.txt\nsub\n");

        // ls -R recursive with headers
        let r_rec = eval_c(h, "ls -R");
        assert_eq!(r_rec.exit_code, 0);
        assert!(r_rec.stdout.contains(".:\n"));
        assert!(r_rec.stdout.contains("./sub:\ninner.txt\n"));

        // ls -F classifies directories with /
        let r_f = eval_c(h, "ls -F");
        assert_eq!(r_f.stdout, "a.txt\nb.txt\nsub/\n");

        // ls -d lists directory itself without contents
        let r_d = eval_c(h, "ls -d sub");
        assert_eq!(r_d.stdout, "sub\n");

        // ls -lh human-readable sizes and -S size sort
        let r_lh = eval_c(h, "ls -lhS");
        assert_eq!(r_lh.exit_code, 0);
        assert!(r_lh.stdout.contains("b.txt"));

        // ls -r reverse
        let r_rev = eval_c(h, "ls -1r");
        assert_eq!(r_rev.stdout, "sub\nb.txt\na.txt\n");

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn phase3_globbing_and_sandbox_protection() {
        let tmp = TempDir::new("p3-glob");
        let internal = tmp.path.join("VibeArborInternal.noindex");
        let db = internal.join("db");
        let work = internal.join("repos").join("app");
        fs::create_dir_all(&db).unwrap();
        fs::create_dir_all(work.join("src")).unwrap();
        fs::write(db.join("secret.json"), "{}").unwrap();
        fs::write(work.join("a.json"), "{}").unwrap();
        fs::write(work.join("b.json"), "{}").unwrap();
        fs::write(work.join(".dot.json"), "{}").unwrap();
        fs::write(work.join("src/one.txt"), "one\n").unwrap();
        fs::write(work.join("src/two.txt"), "two\n").unwrap();

        let h = create_shell(&work, None, None, ptr::null_mut());

        // Unquoted *.json expands sorted, skipping dotfiles
        let r1 = eval_c(h, "echo *.json");
        assert_eq!(r1.stdout, "a.json b.json\n");

        // Dotfile explicit pattern
        let r_dot = eval_c(h, "echo .*.json");
        assert_eq!(r_dot.stdout, ".dot.json\n");

        // Quoted or escaped globs do NOT expand
        let r_q1 = eval_c(h, r#"echo "*.json" '*.json' \*.json"#);
        assert_eq!(r_q1.stdout, "*.json *.json *.json\n");

        // Nested path glob
        let r_dir = eval_c(h, "cat src/*.txt");
        assert_eq!(r_dir.exit_code, 0);
        assert_eq!(r_dir.stdout, "one\ntwo\n");

        // Zero match stays literal
        let r_zero = eval_c(h, "echo *.missing");
        assert_eq!(r_zero.stdout, "*.missing\n");

        // Protected DB directory cannot be globbed
        let r_db = eval_c(h, "echo ../../db/*");
        assert_eq!(r_db.stdout, "../../db/*\n");
        assert!(!r_db.stdout.contains("secret.json"));

        // Globbing parent internal dir skips db
        let r_parent = eval_c(h, "echo ../../*");
        assert!(!r_parent.stdout.contains("db"));
        assert!(r_parent.stdout.contains("repos"));

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn phase3_command_substitution_and_backticks() {
        let tmp = TempDir::new("p3-subst");
        fs::write(tmp.path.join("f.txt"), "world\n\n").unwrap();

        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        let r1 = eval_c(h, r#"echo "x: $(cat f.txt)""#);
        assert_eq!(r1.exit_code, 0);
        assert_eq!(r1.stdout, "x: world\n");

        let r2 = eval_c(h, "echo $(echo $(printf hi))");
        assert_eq!(r2.exit_code, 0);
        assert_eq!(r2.stdout, "hi\n");

        let r3 = eval_c(h, r#"echo `printf backtick` "q: `printf ok`""#);
        assert_eq!(r3.exit_code, 0);
        assert_eq!(r3.stdout, "backtick q: ok\n");

        let r4 = eval_c(h, "echo '$(cat f.txt)'");
        assert_eq!(r4.stdout, "$(cat f.txt)\n");

        let r5 = eval_c(h, "X=$(echo ok); echo $X");
        assert_eq!(r5.stdout, "ok\n");

        // Word splitting on unquoted vs quoted command subst
        let r6 = eval_c(h, r#"printf "%s|" $(printf "a  b\nc\n")"#);
        assert_eq!(r6.stdout, "a|b|c|");

        let r7 = eval_c(h, r#"printf "%s|" "$(printf "a  b\n")""#);
        assert_eq!(r7.stdout, "a  b|");

        // Syntax error on unterminated $(...)
        let r_err = eval_c(h, "echo $(unterminated");
        assert_eq!(r_err.exit_code, 2);

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn phase3_compound_commands_and_keywords_in_args() {
        let tmp = TempDir::new("p3-ctrl");
        fs::write(tmp.path.join("a.txt"), "alpha\n").unwrap();
        fs::write(tmp.path.join("b.txt"), "beta\n").unwrap();

        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // for loop over glob
        let r_for = eval_c(h, r#"for f in *.txt; do echo "[$f]"; done"#);
        assert_eq!(r_for.exit_code, 0);
        assert_eq!(r_for.stdout, "[a.txt]\n[b.txt]\n");

        // if/elif/else/fi with test/[
        let r_if = eval_c(
            h,
            "if [ -f a.txt ]; then echo yes; else echo no; fi; if [ -f missing ]; then echo no; elif [ -d . ]; then echo dir; fi",
        );
        assert_eq!(r_if.exit_code, 0);
        assert_eq!(r_if.stdout, "yes\ndir\n");

        // while loop with break & continue
        let r_while = eval_c(
            h,
            r#"X=0; while [ "$X" != "5" ]; do
                if [ "$X" = "0" ]; then X=1; continue; fi
                if [ "$X" = "1" ]; then echo one; X=2; continue; fi
                if [ "$X" = "2" ]; then echo two; break; fi
            done; echo "done:$X""#,
        );
        assert_eq!(r_while.exit_code, 0);
        assert_eq!(r_while.stdout, "one\ntwo\ndone:2\n");

        // Brace group piped and mutating session env
        let r_brace = eval_c(h, "{ echo a; echo b; } | wc -l");
        assert_eq!(r_brace.exit_code, 0);
        assert_eq!(r_brace.stdout.trim(), "2");

        let r_brace_mut = eval_c(h, "{ BRACE_VAR=kept; }; echo $BRACE_VAR");
        assert_eq!(r_brace_mut.stdout, "kept\n");

        // Keywords in non-command position must remain ordinary arguments
        let r_args = eval_c(h, "echo for done if { } '{a:1}'");
        assert_eq!(r_args.exit_code, 0);
        assert_eq!(r_args.stdout, "for done if { } {a:1}\n");

        let r_grep_kw = eval_c(h, "grep alpha a.txt");
        assert_eq!(r_grep_kw.exit_code, 0);
        assert_eq!(r_grep_kw.stdout, "alpha\n");

        let r_jq = eval_c(h, r#"echo '{"a":1}' | jq -c '.'"#);
        assert_eq!(r_jq.exit_code, 0);
        assert_eq!(r_jq.stdout, "{\"a\":1}\n");

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn phase3_grep_and_rg_enhancements() {
        let tmp = TempDir::new("p3-search");
        fs::write(
            tmp.path.join("notes.txt"),
            "line1\nmatch_alpha\nline3\nline4\nline5\nmatch_beta word\nfoobar\n",
        )
        .unwrap();
        fs::write(tmp.path.join("pats.txt"), "alpha\nbeta\n").unwrap();

        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // -A, -B, -C with -- separator
        let r_ctx = eval_c(h, "grep -n -B 1 -A 1 match_ notes.txt");
        assert_eq!(r_ctx.exit_code, 0);
        assert_eq!(
            r_ctx.stdout,
            "1-line1\n2:match_alpha\n3-line3\n--\n5-line5\n6:match_beta word\n7-foobar\n"
        );

        let r_c = eval_c(h, "grep -C1 match_alpha notes.txt");
        assert_eq!(r_c.stdout, "line1\nmatch_alpha\nline3\n");

        // Multiple -e and -f
        let r_e = eval_c(h, "grep -e alpha -e foobar notes.txt");
        assert_eq!(r_e.stdout, "match_alpha\nfoobar\n");

        let r_f = eval_c(h, "grep -f pats.txt notes.txt");
        assert_eq!(r_f.stdout, "match_alpha\nmatch_beta word\n");

        // -o only-matching
        let r_o = eval_c(h, "grep -o 'match_[a-z]+' notes.txt");
        assert_eq!(r_o.stdout, "match_alpha\nmatch_beta\n");

        // -q quiet
        let r_q = eval_c(h, "grep -q alpha notes.txt");
        assert_eq!(r_q.exit_code, 0);
        assert_eq!(r_q.stdout, "");

        // -w whole word
        let r_w = eval_c(h, "grep -w foo notes.txt");
        assert_eq!(r_w.exit_code, 1);
        let r_w2 = eval_c(h, "grep -w word notes.txt");
        assert_eq!(r_w2.exit_code, 0);
        assert_eq!(r_w2.stdout, "match_beta word\n");

        // -m max count, -H / -h
        let r_mh = eval_c(h, "grep -H -m 1 match_ notes.txt");
        assert_eq!(r_mh.stdout, "notes.txt:match_alpha\n");

        let r_noh = eval_c(h, "grep -h match_ notes.txt pats.txt");
        assert_eq!(r_noh.stdout, "match_alpha\nmatch_beta word\n");

        // rg -A/-B/-C/-o/-q/-c/-w
        let rg_o = eval_c(h, "rg -N -o 'match_[a-z]+' notes.txt");
        assert_eq!(rg_o.exit_code, 0);
        assert_eq!(rg_o.stdout, "match_alpha\nmatch_beta\n");

        let rg_c = eval_c(h, "rg -c match_ notes.txt");
        assert_eq!(rg_c.stdout, "2\n");

        let rg_c_dir = eval_c(h, "rg -c match_");
        assert!(rg_c_dir.stdout.contains("notes.txt:2\n"));

        let rg_q = eval_c(h, "rg -q word notes.txt");
        assert_eq!(rg_q.exit_code, 0);
        assert_eq!(rg_q.stdout, "");

        let rg_w = eval_c(h, "rg -N -w foo notes.txt");
        assert_eq!(rg_w.exit_code, 1);

        let rg_ctx = eval_c(h, "rg -C 1 match_alpha notes.txt");
        assert_eq!(rg_ctx.exit_code, 0);
        assert!(rg_ctx.stdout.contains("1-line1"));
        assert!(rg_ctx.stdout.contains("2:match_alpha"));
        assert!(rg_ctx.stdout.contains("3-line3"));

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn phase3_command_tee_test_diff_xargs_timeout() {
        let tmp = TempDir::new("p3-utils");
        fs::write(tmp.path.join("left.txt"), "one\ntwo\nthree\n").unwrap();
        fs::write(tmp.path.join("right.txt"), "one\nTWO\nthree\nfour\n").unwrap();
        fs::create_dir_all(tmp.path.join("dir_a")).unwrap();
        fs::create_dir_all(tmp.path.join("dir_b")).unwrap();
        fs::write(tmp.path.join("dir_a/x.txt"), "same\n").unwrap();
        fs::write(tmp.path.join("dir_b/x.txt"), "same\n").unwrap();
        fs::write(tmp.path.join("dir_b/only_b.txt"), "extra\n").unwrap();

        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // command -v / -V / exec
        let r_cmd = eval_c(h, "command -v echo git missing_cmd");
        assert_eq!(r_cmd.exit_code, 1);
        assert_eq!(r_cmd.stdout, "echo\n/usr/local/bin/git\n");

        let r_cmd_v = eval_c(h, "command -V ls git");
        assert_eq!(r_cmd_v.exit_code, 0);
        assert!(r_cmd_v.stdout.contains("ls is a shell builtin"));
        assert!(r_cmd_v.stdout.contains("git is /usr/local/bin/git"));

        let r_cmd_run = eval_c(h, "command echo hello");
        assert_eq!(r_cmd_run.stdout, "hello\n");

        // tee / tee -a + sandbox escape
        let r_tee = eval_c(h, "echo line1 | tee t.txt | wc -l; echo line2 | tee -a t.txt");
        assert_eq!(r_tee.exit_code, 0);
        assert_eq!(r_tee.stdout.lines().next().unwrap().trim(), "1");
        assert_eq!(fs::read_to_string(tmp.path.join("t.txt")).unwrap(), "line1\nline2\n");

        let r_tee_esc = eval_c(h, "echo bad | tee ../../escape.txt");
        assert_eq!(r_tee_esc.exit_code, 1);
        assert!(r_tee_esc.stderr.contains("Access denied"));

        // test / [
        let r_test = eval_c(
            h,
            "[ -f left.txt -a -s left.txt ] && test 10 -gt 2 && [ ! -d left.txt ] && echo ok",
        );
        assert_eq!(r_test.exit_code, 0);
        assert_eq!(r_test.stdout, "ok\n");

        // diff -u / -q / -i / -r
        let r_diff_u = eval_c(h, "diff -u left.txt right.txt");
        assert_eq!(r_diff_u.exit_code, 1);
        assert!(r_diff_u.stdout.contains("--- left.txt\n+++ right.txt\n"));
        assert!(r_diff_u.stdout.contains("-two\n+TWO\n"));
        assert!(r_diff_u.stdout.contains("+four\n"));

        let r_diff_q = eval_c(h, "diff -q left.txt right.txt");
        assert_eq!(r_diff_q.exit_code, 1);
        assert_eq!(r_diff_q.stdout, "Files left.txt and right.txt differ\n");

        let r_diff_i2 = eval_c(h, "printf 'ONE\nTWO\nTHREE\n' | diff -i - left.txt");
        assert_eq!(r_diff_i2.exit_code, 0);

        let r_diff_r = eval_c(h, "diff -r dir_a dir_b");
        assert_eq!(r_diff_r.exit_code, 1);
        assert!(r_diff_r.stdout.contains("Only in dir_b: only_b.txt"));

        // xargs
        let r_x1 = eval_c(h, "printf 'a b c\n' | xargs -n 2 echo item:");
        assert_eq!(r_x1.exit_code, 0);
        assert_eq!(r_x1.stdout, "item: a b\nitem: c\n");

        let r_x2 = eval_c(h, "printf 'alpha\nbeta\n' | xargs -I {} echo [{}]");
        assert_eq!(r_x2.exit_code, 0);
        assert_eq!(r_x2.stdout, "[alpha]\n[beta]\n");

        let r_x0 = eval_c(h, r#"printf 'one\0two words\0' | xargs -0 -n 1 printf '<%s>'"#);
        assert_eq!(r_x0.exit_code, 0);
        assert_eq!(r_x0.stdout, "<one><two words>");

        let r_xr = eval_c(h, "printf '' | xargs -r echo should_not_run");
        assert_eq!(r_xr.exit_code, 0);
        assert_eq!(r_xr.stdout, "");

        let r_xdef = eval_c(h, "printf 'x y' | xargs");
        assert_eq!(r_xdef.stdout, "x y\n");

        // timeout
        let r_to_fast = eval_c(h, "timeout 1 echo fast");
        assert_eq!(r_to_fast.exit_code, 0);
        assert_eq!(r_to_fast.stdout, "fast\n");

        let r_to_slow = eval_c(h, "timeout 0.03 sleep 1");
        assert_eq!(r_to_slow.exit_code, 124);

        let r_to_bad = eval_c(h, "timeout nope echo hi");
        assert_eq!(r_to_bad.exit_code, 125);

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn phase3_sed_and_awk() {
        let tmp = TempDir::new("p3-sed-awk");
        fs::write(tmp.path.join("edit.txt"), "foo 1\nbar 2\nfoo 3\n").unwrap();
        fs::write(
            tmp.path.join("data.csv"),
            "name:dept:score\nalice:eng:10\nbob:ops:20\ncarol:eng:15\n",
        )
        .unwrap();

        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // sed -n '2,3p', s/a/b/g, s|a|b|, \1 capture groups, /pat/d, -i + sandbox escape
        let r_s1 = eval_c(h, "printf 'a\nb\nc\nd\n' | sed -n '2,3p'");
        assert_eq!(r_s1.exit_code, 0);
        assert_eq!(r_s1.stdout, "b\nc\n");

        let r_s2 = eval_c(h, "echo 'a a a' | sed 's/a/b/g; s|b|c|'");
        assert_eq!(r_s2.stdout, "c b b\n");

        let r_s3 = eval_c(h, r#"echo 'hello world' | sed 's/\([a-z]*\) \([a-z]*\)/\2-\1/'"#);
        assert_eq!(r_s3.exit_code, 0);
        assert_eq!(r_s3.stdout, "world-hello\n");

        let r_s4 = eval_c(h, "sed '/bar/d' edit.txt");
        assert_eq!(r_s4.stdout, "foo 1\nfoo 3\n");

        let r_si = eval_c(h, "sed -i 's/foo/baz/g' edit.txt && cat edit.txt");
        assert_eq!(r_si.exit_code, 0);
        assert_eq!(r_si.stdout, "baz 1\nbar 2\nbaz 3\n");

        let r_s_esc = eval_c(h, "sed -i 's/a/b/' ../../outside.txt");
        assert_eq!(r_s_esc.exit_code, 1);
        assert!(r_s_esc.stderr.contains("Access denied"));

        // awk: {print $1, $2}, -F:, NR>1, /pat/, BEGIN/END aggregation, arrays, builtins, -v
        let r_a1 = eval_c(h, "printf 'one two three\n' | awk '{print $1, $3}'");
        assert_eq!(r_a1.exit_code, 0);
        assert_eq!(r_a1.stdout, "one three\n");

        let r_a2 = eval_c(
            h,
            r#"awk -F: -v tag=ok 'NR>1 { sum += $3; cnt[$2]++ } END { print tag, sum, cnt["eng"] }' data.csv"#,
        );
        assert_eq!(r_a2.exit_code, 0);
        assert_eq!(r_a2.stdout, "ok 45 2\n");

        let r_a3 = eval_c(h, "awk -F: '/eng/ { print $1 }' data.csv");
        assert_eq!(r_a3.stdout, "alice\ncarol\n");

        let r_a4 = eval_c(
            h,
            r#"echo 'Hello World' | awk '{ gsub(/l/, "x"); print length($0), substr(tolower($0), 1, 5) }'"#,
        );
        assert_eq!(r_a4.exit_code, 0);
        assert_eq!(r_a4.stdout, "11 hexxo\n");

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn phase3_nested_loops_which_and_advanced_sed_awk() {
        let tmp = TempDir::new("p3-edge");
        fs::write(tmp.path.join("s.sed"), "y/abc/ABC/\n").unwrap();

        let h = create_shell(&tmp.path, None, Some(mock_external_cb), ptr::null_mut());

        // `until` loop and `break 2` / `continue 2`
        let r_nested = eval_c(
            h,
            r#"for i in 1 2; do
                for j in a b c; do
                    if [ "$j" = "b" ]; then continue 2; fi
                    echo "$i:$j"
                done
                echo "after:$i"
            done"#,
        );
        assert_eq!(r_nested.exit_code, 0);
        assert_eq!(r_nested.stdout, "1:a\n2:a\n");

        let r_break2 = eval_c(
            h,
            r#"for i in 1 2; do
                for j in x y; do
                    echo "$i:$j"
                    break 2
                done
            done"#,
        );
        assert_eq!(r_break2.stdout, "1:x\n");

        let r_until = eval_c(
            h,
            r#"N=0; until [ "$N" -eq 3 ]; do echo "$N"; N=$(printf '%s' "$N" | tr 012 123); done"#,
        );
        assert_eq!(r_until.exit_code, 0);
        assert_eq!(r_until.stdout, "0\n1\n2\n");

        // `test` with parentheses and `-o`
        let r_paren = eval_c(h, "[ \\( -f s.sed -o -f nope \\) -a -s s.sed ] && echo hit");
        assert_eq!(r_paren.stdout, "hit\n");

        // `which` reports all new Phase 3 builtins
        let r_which = eval_c(h, "which command xargs timeout tee test [ diff sed awk break continue");
        assert_eq!(r_which.exit_code, 0);

        // `xargs` delegating to external command (`git`)
        let r_xargs_git = eval_c(h, "printf 'status\n' | xargs git");
        assert_eq!(r_xargs_git.exit_code, 0);
        assert!(r_xargs_git.stdout.contains("args=git,status"));

        // `sed -f` + `-E` + `y///`
        let r_sed_f = eval_c(h, "echo 'abc xyz' | sed -f s.sed");
        assert_eq!(r_sed_f.stdout, "ABC xyz\n");

        let r_sed_e = eval_c(h, "echo '123-abc' | sed -E 's/([0-9]+)-([a-z]+)/\\2:\\1/'");
        assert_eq!(r_sed_e.stdout, "abc:123\n");

        // `awk` split, printf, for-in
        let r_awk_more = eval_c(
            h,
            r#"echo 'x,y,z' | awk '{ n=split($0, a, ","); for (i=1; i<=n; i++) printf "%d:%s ", i, a[i] }'"#,
        );
        assert_eq!(r_awk_more.exit_code, 0);
        assert_eq!(r_awk_more.stdout, "1:x 2:y 3:z ");

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn code_review_sed_regex_and_grep_fixes() {
        let tmp = TempDir::new("cr-sed-grep");
        fs::write(tmp.path.join("orig.txt"), "hello world\nHello World\n").unwrap();
        fs::write(tmp.path.join("utf8.txt"), "café αβγ café\n").unwrap();
        #[cfg(unix)]
        std::os::unix::fs::symlink(tmp.path.join("orig.txt"), tmp.path.join("link.txt")).unwrap();

        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // 10,000-char line through `sed 's/.*//'` and `sed -E 's/(a+)+/x/'` and capture `sed -E 's/(.*)/\1/'` (no stack overflow!)
        let long_a = "a".repeat(10_000);
        let cmd_nfa = format!("printf '%s\\n' '{long_a}' | sed 's/.*//'");
        let r_nfa = eval_c(h, &cmd_nfa);
        assert_eq!(r_nfa.exit_code, 0);
        assert_eq!(r_nfa.stdout, "\n");

        let cmd_nested = format!("printf '%s\\n' '{long_a}' | sed -E 's/(a+)+/x/'");
        let r_nested = eval_c(h, &cmd_nested);
        assert_eq!(r_nested.exit_code, 0);
        assert_eq!(r_nested.stdout, "x\n");

        let cmd_cap = format!("printf '%s\\n' '{long_a}' | sed -E 's/(.*)/\\1/'");
        let r_cap = eval_c(h, &cmd_cap);
        assert_eq!(r_cap.exit_code, 0);
        assert_eq!(r_cap.stdout, format!("{long_a}\n"));

        // sed -i.bak backup creation
        let r_bak = eval_c(h, "sed -i.bak 's/hello/hi/' orig.txt");
        assert_eq!(r_bak.exit_code, 0);
        assert_eq!(
            fs::read_to_string(tmp.path.join("orig.txt.bak")).unwrap(),
            "hello world\nHello World\n"
        );
        assert_eq!(
            fs::read_to_string(tmp.path.join("orig.txt")).unwrap(),
            "hi world\nHello World\n"
        );

        // sed -i stdin refusal
        let r_stdin = eval_c(h, "echo hi | sed -i 's/h/H/'");
        assert_eq!(r_stdin.exit_code, 1);
        assert!(r_stdin.stderr.contains("-i may not be used with stdin"));

        // sed -i symlink refusal
        #[cfg(unix)]
        {
            let r_sym = eval_c(h, "sed -i 's/hi/yo/' link.txt");
            assert_eq!(r_sym.exit_code, 1);
            assert!(r_sym.stderr.contains("refusing to edit symbolic link in-place"));
            assert_eq!(
                fs::read_to_string(tmp.path.join("orig.txt")).unwrap(),
                "hi world\nHello World\n"
            );
        }

        // sed `q` prints current line vs `-nq`
        let r_q = eval_c(h, "printf 'one\\ntwo\\nthree\\n' | sed '2q'");
        assert_eq!(r_q.exit_code, 0);
        assert_eq!(r_q.stdout, "one\ntwo\n");

        let r_nq = eval_c(h, "printf 'one\\ntwo\\nthree\\n' | sed -n '2q'");
        assert_eq!(r_nq.exit_code, 0);
        assert_eq!(r_nq.stdout, "");

        // sed out-of-range \9 backref and case-insensitive s/pat/repl/i
        let r_backref = eval_c(h, r#"echo 'abc' | sed 's/\(a\)bc/\1\9/'"#);
        assert_eq!(r_backref.exit_code, 0);
        assert_eq!(r_backref.stdout, "a\n");

        let r_ci = eval_c(h, "echo 'HeLLo' | sed 's/hello/bye/i'");
        assert_eq!(r_ci.exit_code, 0);
        assert_eq!(r_ci.stdout, "bye\n");

        // grep -o with multi-byte UTF-8
        let r_utf8 = eval_c(h, "grep -o 'café' utf8.txt");
        assert_eq!(r_utf8.exit_code, 0);
        assert_eq!(r_utf8.stdout, "café\ncafé\n");

        // grep exit 2 when mixing matched file + missing file
        let r_mix = eval_c(h, "grep hi orig.txt does_not_exist.txt");
        assert_eq!(r_mix.exit_code, 2);
        assert!(r_mix.stdout.contains("orig.txt:hi world"));
        assert!(!r_mix.stderr.is_empty());

        // find_all_matches capture-mode `$` single match on "abc" matching NFA mode
        let re_nfa = crate::regex_engine::RegexPattern::compile("$", false, false).unwrap();
        let re_cap = crate::regex_engine::RegexPattern::compile_with_captures("$", false).unwrap();
        assert_eq!(re_nfa.find_all_matches("abc"), vec![(3, 3)]);
        assert_eq!(re_cap.find_all_matches("abc"), vec![(3, 3)]);

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn code_review_diff_xargs_timeout_test_and_awk_fixes() {
        let tmp = TempDir::new("cr-utils-awk");
        let outside = TempDir::new("cr-outside");
        fs::write(outside.path.join("secret.txt"), "outside\n").unwrap();

        let internal_db = tmp.path.join("VibeArborInternal.noindex").join("db");
        fs::create_dir_all(&internal_db).unwrap();
        fs::write(internal_db.join("keys.json"), "secret").unwrap();

        fs::write(tmp.path.join("e1.txt"), "").unwrap();
        fs::write(tmp.path.join("e2.txt"), "").unwrap();
        fs::write(tmp.path.join("nl.txt"), "a\n").unwrap();
        fs::write(tmp.path.join("no_nl.txt"), "a").unwrap();
        fs::create_dir_all(tmp.path.join("da")).unwrap();
        fs::create_dir_all(tmp.path.join("db_dir")).unwrap();
        fs::write(tmp.path.join("da/f.txt"), "same\n").unwrap();
        fs::write(tmp.path.join("db_dir/f.txt"), "same\n").unwrap();
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(
                outside.path.join("secret.txt"),
                tmp.path.join("da/escape_link.txt"),
            )
            .unwrap();
            std::os::unix::fs::symlink(tmp.path.join("nl.txt"), tmp.path.join("good_link")).unwrap();
            std::os::unix::fs::symlink(
                outside.path.join("secret.txt"),
                tmp.path.join("esc_link"),
            )
            .unwrap();
            std::os::unix::fs::symlink(
                internal_db.join("keys.json"),
                tmp.path.join("db_link"),
            )
            .unwrap();
        }

        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // diff: empty files, trailing-newline difference, -r skipping escaping symlink, exit 2
        let r_empty = eval_c(h, "diff e1.txt e2.txt");
        assert_eq!(r_empty.exit_code, 0);
        assert_eq!(r_empty.stdout, "");

        let r_nl_u = eval_c(h, "diff -u nl.txt no_nl.txt");
        assert_eq!(r_nl_u.exit_code, 1);
        assert!(r_nl_u.stdout.contains("\\ No newline at end of file"));

        let r_nl_n = eval_c(h, "diff nl.txt no_nl.txt");
        assert_eq!(r_nl_n.exit_code, 1);
        assert!(r_nl_n.stdout.contains("\\ No newline at end of file"));

        let r_diff_r = eval_c(h, "diff -r da db_dir");
        assert_eq!(r_diff_r.exit_code, 0);
        assert_eq!(r_diff_r.stdout, "");

        let r_diff_missing = eval_c(h, "diff nl.txt missing.txt");
        assert_eq!(r_diff_missing.exit_code, 2);

        let r_diff_dir_file = eval_c(h, "diff da nl.txt");
        assert_eq!(r_diff_dir_file.exit_code, 2);

        // xargs: exit 123 on failing child, quoted items with spaces/escaped quotes
        let r_x_fail = eval_c(h, "printf 'a b\\n' | xargs -n 1 false");
        assert_eq!(r_x_fail.exit_code, 123);

        let r_x_quotes = eval_c(
            h,
            r#"printf '"hello world" '\''foo'\'' a\"b\n' | xargs -n 1 printf '[%s]'"#,
        );
        assert_eq!(r_x_quotes.exit_code, 0);
        assert_eq!(r_x_quotes.stdout, "[hello world][foo][a\"b]");

        // timeout: --preserve-status, timeout 0, pre-set outer interrupt_flag
        let r_to_pres = eval_c(h, "timeout --preserve-status 0.03 sleep 1");
        assert_eq!(r_to_pres.exit_code, 130);

        let r_to_zero = eval_c(h, "timeout 0 echo instant");
        assert_eq!(r_to_zero.exit_code, 0);
        assert_eq!(r_to_zero.stdout, "instant\n");

        let handle_ref = unsafe { &*h };
        let pre_flag = AtomicBool::new(true);
        let mut sess = handle_ref.session.lock().unwrap().clone();
        let r_to_int = eval_script(&mut sess, "timeout 1 sleep 1", &pre_flag);
        assert_eq!(r_to_int.exit_code, 130);

        // test -L / -h (inside-sandbox vs escaping/db) and exit 2 on invalid integer/syntax
        #[cfg(unix)]
        {
            let r_tl = eval_c(
                h,
                "test -L good_link && [ -h good_link ] && test ! -L esc_link && test ! -L db_link && echo ok",
            );
            assert_eq!(r_tl.exit_code, 0);
            assert_eq!(r_tl.stdout, "ok\n");
            assert_eq!(eval_c(h, "test -L esc_link").exit_code, 1);
            assert_eq!(eval_c(h, "test -L db_link").exit_code, 1);
        }
        let r_t_bad_int = eval_c(h, "test abc -gt 1");
        assert_eq!(r_t_bad_int.exit_code, 2);
        let r_t_bad_syn = eval_c(h, "[ -f nl.txt");
        assert_eq!(r_t_bad_syn.exit_code, 2);

        // awk: division by zero, regex FS, $0 vs $i cross-mutation, missing printf args, substr 1e30, printf %999999999s
        let r_div0 = eval_c(h, "awk 'BEGIN { print 1 / 0 }'");
        assert_eq!(r_div0.exit_code, 1);
        assert!(r_div0.stderr.contains("division by zero"));

        let r_mod0 = eval_c(h, "awk 'BEGIN { print 1 % 0 }'");
        assert_eq!(r_mod0.exit_code, 1);
        assert!(r_mod0.stderr.contains("division by zero"));

        let r_regex_fs = eval_c(h, r#"printf 'a, b;  c\n' | awk -F '[,;][ ]*' '{ print $1 "|" $2 "|" $3 }'"#);
        assert_eq!(r_regex_fs.exit_code, 0);
        assert_eq!(r_regex_fs.stdout, "a|b|c\n");

        let r_mut = eval_c(h, r#"echo 'one two' | awk '{ $2 = "TWO"; print $0; $0 = "x y z"; print $3 }'"#);
        assert_eq!(r_mut.exit_code, 0);
        assert_eq!(r_mut.stdout, "one TWO\nz\n");

        let r_printf_missing = eval_c(h, r#"awk 'BEGIN { printf "%s:%d\n", "hi" }'"#);
        assert_eq!(r_printf_missing.exit_code, 0);
        assert_eq!(r_printf_missing.stdout, "hi:0\n");

        let r_substr = eval_c(h, r#"awk 'BEGIN { print substr("abc", 2, 1e30) }'"#);
        assert_eq!(r_substr.exit_code, 0);
        assert_eq!(r_substr.stdout, "bc\n");

        let r_printf_oom = eval_c(h, r#"awk 'BEGIN { s = sprintf("%999999999s", "x"); f = sprintf("%.999999999f", 1.0); print length(s), (length(f) <= 5000) }'"#);
        assert_eq!(r_printf_oom.exit_code, 0);
        assert_eq!(r_printf_oom.stdout, "4096 1\n");

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn code_review_loops_globs_and_parser_braces() {
        let tmp = TempDir::new("cr-eval-parser");
        fs::write(tmp.path.join("feed.txt"), "from-file\n").unwrap();
        fs::write(tmp.path.join("alpha.txt"), "a\n").unwrap();
        fs::write(tmp.path.join("beta.txt"), "b\n").unwrap();

        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // Loop stdin redirection (`for` and `while`)
        let r_for_in = eval_c(h, "for x in 1 2; do cat; done < feed.txt");
        assert_eq!(r_for_in.exit_code, 0);
        assert_eq!(r_for_in.stdout, "from-file\n");

        let r_while_in = eval_c(h, "while true; do cat; break; done < feed.txt");
        assert_eq!(r_while_in.exit_code, 0);
        assert_eq!(r_while_in.stdout, "from-file\n");

        // Loop flushing pager output (e.g. `less` inside loop)
        let r_loop_pager = eval_c(h, "for x in 1; do less feed.txt; done");
        assert_eq!(r_loop_pager.exit_code, 0);
        assert_eq!(r_loop_pager.stdout, "from-file\n");

        // Absolute-path sandboxed glob (`echo "$PWD"/*.txt`) vs outside-sandbox literal
        let r_abs_glob = eval_c(h, r#"echo "$PWD"/*.txt"#);
        assert_eq!(r_abs_glob.exit_code, 0);
        assert!(r_abs_glob.stdout.contains("alpha.txt"));
        assert!(r_abs_glob.stdout.contains("beta.txt"));
        assert!(r_abs_glob.stdout.contains("feed.txt"));

        let r_out_glob = eval_c(h, "echo /etc/*");
        assert_eq!(r_out_glob.exit_code, 0);
        assert_eq!(r_out_glob.stdout, "/etc/*\n");

        // `${...}` brace scanner with quotes and UTF-8 backslash
        let r_brace_dq = eval_c(h, r#"echo ${unset_var:-"}"}"#);
        assert_eq!(r_brace_dq.exit_code, 0);
        assert_eq!(r_brace_dq.stdout, "\"}\"\n");

        let r_brace_sq = eval_c(h, r#"echo ${unset_var:-'}'}"#);
        assert_eq!(r_brace_sq.exit_code, 0);
        assert_eq!(r_brace_sq.stdout, "'}'\n");

        let r_brace_utf8 = eval_c(h, "echo ${unset_var:-\\é}");
        assert_eq!(r_brace_utf8.exit_code, 0);
        assert_eq!(r_brace_utf8.stdout, "\\é\n");

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn track_b_printf_posix_and_oom_bounds() {
        let tmp = TempDir::new("printf-p0");
        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // Flags, width, precision, * width/prec, hex/oct/char literals
        let r1 = eval_c(h, r#"printf "|%-6s|%05d|%+d|% d|%#x|%#X|%#o|%.3s|" "hi" 42 7 7 255 255 8 "hello""#);
        assert_eq!(r1.exit_code, 0);
        assert_eq!(r1.stdout, "|hi    |00042|+7| 7|0xff|0XFF|010|hel|");

        let r_star = eval_c(h, r#"printf "|%*.*s|%*d|" 6 2 "hello" -4 9"#);
        assert_eq!(r_star.exit_code, 0);
        assert_eq!(r_star.stdout, "|    he|9   |");

        let r_int_forms = eval_c(h, r#"printf "%d %u %d %d" 0x1f 077 "'A" -5"#);
        assert_eq!(r_int_forms.exit_code, 0);
        assert_eq!(r_int_forms.stdout, "31 63 65 -5");

        let r_float = eval_c(h, r#"printf "%.2f|%.2e|%g|%g|%%|%c" 3.14159 123.4 0.000012 1.500 "Z""#);
        assert_eq!(r_float.exit_code, 0);
        assert_eq!(r_float.stdout, "3.14|1.23e+02|1.2e-05|1.5|%|Z");

        let r_esc = eval_c(h, r#"printf "\x41\u0042\0103\a\b\f\v""#);
        assert_eq!(r_esc.exit_code, 0);
        assert_eq!(r_esc.stdout, "ABC\x07\x08\x0c\x0b");

        let r_b = eval_c(h, r#"printf "%b" 'a\tb\n\0101\cignored'"#);
        assert_eq!(r_b.exit_code, 0);
        assert_eq!(r_b.stdout, "a\tb\nA");

        // OOM width & precision caps
        let r_oom_w = eval_c(h, "printf '%999999999s' x");
        assert_ne!(r_oom_w.exit_code, 0);
        assert!(r_oom_w.stderr.contains("exceeds maximum"));

        let r_oom_p = eval_c(h, "printf '%.999999999s' x");
        assert_ne!(r_oom_p.exit_code, 0);
        assert!(r_oom_p.stderr.contains("exceeds maximum"));

        let r_oom_star = eval_c(h, "printf '%*s' 100000 x");
        assert_ne!(r_oom_star.exit_code, 0);

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn track_b_arith_expansion_and_ansi_c_quoting() {
        let tmp = TempDir::new("arith-ansic");
        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // Precedence, ternary, bitwise, logical, hex/octal, assignments, pre/post inc/dec
        let r_ops = eval_c(
            h,
            "echo $((1 + 2 * 3)) $(((1 + 2) * 3)) $((0xff & 0x0f)) $((010 + 2)) $((2 < 3 ? 10 : 20))",
        );
        assert_eq!(r_ops.exit_code, 0);
        assert_eq!(r_ops.stdout, "7 9 15 10 10\n");

        let r_assign = eval_c(
            h,
            "X=5; echo $((X += 3)) $((X++)) $((++X)) $((--X)) $((X *= 2)) $X",
        );
        assert_eq!(r_assign.exit_code, 0);
        assert_eq!(r_assign.stdout, "8 8 10 9 18 18\n");

        let r_dollar_var = eval_c(h, "Y=4; echo $(($Y + $UNSET_V + 1)) $(( $(echo 5) * 2 ))");
        assert_eq!(r_dollar_var.exit_code, 0);
        assert_eq!(r_dollar_var.stdout, "5 10\n");

        // Short-circuit prevents div-by-zero in untaken branches
        let r_sc = eval_c(h, "echo $((1 || (1 / 0))) $((0 && (1 / 0))) $((1 ? 42 : (1 / 0)))");
        assert_eq!(r_sc.exit_code, 0);
        assert_eq!(r_sc.stdout, "1 0 42\n");

        // Div/mod by zero, overflow/shift safety, depth cap
        assert_ne!(eval_c(h, "echo $((1 / 0))").exit_code, 0);
        assert_ne!(eval_c(h, "echo $((1 % 0))").exit_code, 0);
        assert_ne!(eval_c(h, "echo $((1 << 64))").exit_code, 0);

        let mut arith_env = BTreeMap::new();
        assert_eq!(arith::eval_arith("-9223372036854775808 / -1", &mut arith_env), Ok(i64::MIN));
        assert_eq!(arith::eval_arith("-9223372036854775808 % -1", &mut arith_env), Ok(0));
        assert_eq!(arith::eval_arith("-(-9223372036854775808)", &mut arith_env), Ok(i64::MIN));
        assert!(arith::eval_arith("1 / 0", &mut arith_env).is_err());

        let deep = format!("{}1{}", "(".repeat(70), ")".repeat(70));
        assert!(arith::eval_arith(&deep, &mut arith_env).is_err());
        let r_deep = eval_c(h, &format!("echo $(({deep}))"));
        assert_ne!(r_deep.exit_code, 0);

        // Recursive self-referencing variable hits MAX_ARITH_DEPTH cleanly
        assert_ne!(eval_c(h, "REC=REC; echo $((REC))").exit_code, 0);

        // ANSI-C quoting $'...'
        let r_ansic = eval_c(
            h,
            r#"printf '[%s]' $'a\nb\tc' $'\x41\u00e9\U0001F600\101' $'\a\b\e\f\v\\\'\"' $'\cA\c?' $'*.txt' $''"#,
        );
        assert_eq!(r_ansic.exit_code, 0);
        assert_eq!(
            r_ansic.stdout,
            "[a\nb\tc][Aé😀A][\x07\x08\x1b\x0c\x0b\\\'\"][\x01\x7f][*.txt][]"
        );

        // Inside double quotes, $'...' is literal
        let r_dq_ansic = eval_c(h, r#"printf '%s' "$'\n'""#);
        assert_eq!(r_dq_ansic.exit_code, 0);
        assert_eq!(r_dq_ansic.stdout, "$'\\n'");

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn track_b_read_builtin_and_stdin_cursor() {
        fn assert_send<T: Send>() {}
        assert_send::<ShellSession>();

        let tmp = TempDir::new("read-cursor");
        fs::write(
            tmp.path.join("kv.txt"),
            "alpha:1:extra\nbeta:2\ngamma\\:x:3\n",
        )
        .unwrap();
        fs::write(tmp.path.join("inner.txt"), "one\ntwo\n").unwrap();
        fs::write(tmp.path.join("notrail.txt"), "first\nlast_no_nl").unwrap();

        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // while IFS=: read -r k v; do ...; done < file
        let r_kv = eval_c(
            h,
            r#"while IFS=: read -r k v; do echo "$k=$v"; done < kv.txt; echo "IFS=[$IFS]""#,
        );
        assert_eq!(r_kv.exit_code, 0);
        assert_eq!(r_kv.stdout, "alpha=1:extra\nbeta=2\ngamma\\=x:3\nIFS=[]\n");

        // Without -r, backslash escapes IFS delimiter
        let r_no_r = eval_c(h, r#"printf 'gamma\:x:3\n' | { IFS=: read k v; echo "$k=$v"; }"#);
        assert_eq!(r_no_r.exit_code, 0);
        assert_eq!(r_no_r.stdout, "gamma:x=3\n");

        // Pipeline into while read + break / continue cursor restoration
        let r_nested = eval_c(
            h,
            r#"
            printf "A\nB\nC\n" | while read -r outer; do
                echo "O:$outer"
                if [ "$outer" = "A" ]; then
                    while read -r inner; do
                        echo "I:$inner"
                        break
                    done < inner.txt
                fi
                if [ "$outer" = "B" ]; then
                    echo "X" | while read -r p; do echo "P:$p"; done
                    continue
                fi
                echo "AFTER:$outer"
            done
            "#,
        );
        assert_eq!(r_nested.exit_code, 0);
        assert_eq!(
            r_nested.stdout,
            "O:A\nI:one\nAFTER:A\nO:B\nP:X\nO:C\nAFTER:C\n"
        );

        // Isolation across $(...), idx >= 1 pipeline, and < file inside loop
        let r_iso = eval_c(
            h,
            r#"
            while read -r line; do
                SUB=$(printf "sub\n" | { read -r s; echo "$s"; })
                read -r direct < inner.txt
                echo "$line|$SUB|$direct"
            done < inner.txt
            "#,
        );
        assert_eq!(r_iso.exit_code, 0);
        assert_eq!(r_iso.stdout, "one|sub|one\ntwo|sub|one\n");

        // -d, -n, -p, default REPLY, and last line without trailing \n
        let r_flags = eval_c(
            h,
            r#"printf "abc:def" | while read -r -p "prompt:" -d : a; do read -r -n 2 b; echo "$a|$b"; break; done"#,
        );
        assert_eq!(r_flags.exit_code, 0);
        assert_eq!(r_flags.stdout, "abc|de\n");

        let r_reply = eval_c(h, r#"printf "  keep spaces  \n" | { read -r; echo "[$REPLY]"; }"#);
        assert_eq!(r_reply.exit_code, 0);
        assert_eq!(r_reply.stdout, "[  keep spaces  ]\n");

        let r_notrail = eval_c(
            h,
            r#"while read -r line || [ -n "$line" ]; do echo "[$line]"; done < notrail.txt"#,
        );
        assert_eq!(r_notrail.exit_code, 0);
        assert_eq!(r_notrail.stdout, "[first]\n[last_no_nl]\n");

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn track_b_coreutils_upgrades_and_new_builtins() {
        let tmp = TempDir::new("coreutils-p1");
        fs::write(tmp.path.join("data.txt"), "b:10\na:2\nA:20\nb:3\n").unwrap();
        let mut bin_bytes = Vec::new();
        bin_bytes.extend_from_slice(b"HEAD\x00\xffMID");
        bin_bytes.extend_from_slice(&vec![b'X'; 4096]);
        bin_bytes.extend_from_slice(b"\xfeTAIL");
        fs::write(tmp.path.join("bin.dat"), &bin_bytes).unwrap();

        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // sort -t, -k, -f
        let r_sort = eval_c(h, "sort -t : -k 1,1f -k 2,2nr data.txt");
        assert_eq!(r_sort.exit_code, 0);
        assert_eq!(r_sort.stdout, "A:20\na:2\nb:10\nb:3\n");

        // uniq combinable flags -dc, -uc, -ic
        let r_uniq = eval_c(
            h,
            "printf 'Foo\nfoo\nbar\nbaz\nBAZ\n' | uniq -ic; echo ---; printf 'a\na\nb\n' | uniq -dc; echo ---; printf 'a\na\nb\n' | uniq -uc",
        );
        assert_eq!(r_uniq.exit_code, 0);
        assert_eq!(
            r_uniq.stdout,
            "   2 Foo\n   1 bar\n   2 baz\n---\n   2 a\n---\n   1 b\n"
        );

        // tr classes, -c complement, escapes, unknown class error
        let r_tr = eval_c(
            h,
            r#"printf 'abc 123!@#\t\n' | tr -cd '[:alnum:][:blank:]'; echo; printf 'a1b2!' | tr -c '[:digit:]' 'X'; echo; printf 'a\x07' | tr '\a' 'Z'"#,
        );
        assert_eq!(r_tr.exit_code, 0);
        assert_eq!(r_tr.stdout, "abc 123\t\nX1X2X\naZ");

        let r_tr_err = eval_c(h, "echo hi | tr '[:bogus:]' x");
        assert_ne!(r_tr_err.exit_code, 0);
        assert!(r_tr_err.stderr.contains("invalid character class"));

        // head -c / tail -c bounded streaming + binary safety + suffix
        let r_hc = eval_c(h, "head -c 4 bin.dat; echo; tail -c 4 bin.dat; echo; printf 'abcdef' | head -c 3; echo; printf 'abcdef' | tail -c 2");
        assert_eq!(r_hc.exit_code, 0);
        assert_eq!(r_hc.stdout, "HEAD\nTAIL\nabc\nef");

        let r_hc_big = eval_c(h, "head -c 1k bin.dat | wc -c; head -c 999999999 bin.dat | wc -c");
        assert_eq!(r_hc_big.exit_code, 0);
        // 1k = 1024 raw bytes (with 1 non-UTF8 \xff -> +2 UTF-8 bytes = 1026); full file has \xff and \xfe (+4 UTF-8 bytes)
        assert_eq!(
            r_hc_big.stdout,
            format!("1026\n{}\n", bin_bytes.len() + 4)
        );

        // basename, dirname, realpath, stat, seq
        let r_paths = eval_c(
            h,
            "basename -s .rs src/lib.rs src/eval.rs; basename a/b.txt .txt; dirname a/b/c file /",
        );
        assert_eq!(r_paths.exit_code, 0);
        assert_eq!(r_paths.stdout, "lib\neval\nb\na/b\n.\n/\n");

        let r_rp = eval_c(h, "realpath data.txt");
        assert_eq!(r_rp.exit_code, 0);
        assert!(r_rp.stdout.trim().ends_with("data.txt"));
        assert_ne!(eval_c(h, "realpath ../../outside").exit_code, 0);

        let r_stat = eval_c(h, "stat -c '%n|%s|%F' data.txt && stat -f '%s' data.txt");
        assert_eq!(r_stat.exit_code, 0);
        assert_eq!(r_stat.stdout, "data.txt|18|regular file\n18\n");
        assert_ne!(eval_c(h, "stat ../../outside").exit_code, 0);

        let r_seq = eval_c(h, "seq -s , 3; seq -s ' ' 5 -2 1; seq -s , 0 0.5 1.0");
        assert_eq!(r_seq.exit_code, 0);
        assert_eq!(r_seq.stdout, "1,2,3\n5 3 1\n0.0,0.5,1.0\n");

        let r_seq_oom = eval_c(h, "seq 1 200000");
        assert_ne!(r_seq_oom.exit_code, 0);
        assert!(r_seq_oom.stderr.contains("exceeds maximum"));

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn track_b_grep_rg_and_find_delete_safety() {
        let tmp = TempDir::new("search-find-p1");
        fs::create_dir_all(tmp.path.join("src")).unwrap();
        fs::create_dir_all(tmp.path.join("empty_dir")).unwrap();
        fs::create_dir_all(tmp.path.join(".git")).unwrap();
        fs::create_dir_all(tmp.path.join("VibeArborInternal.noindex/db")).unwrap();
        fs::write(tmp.path.join(".gitignore"), "*.ign\n").unwrap();
        fs::write(tmp.path.join(".hidden.rs"), "secret_hidden_match\n").unwrap();
        fs::write(tmp.path.join(".git/config"), "secret_git_match\n").unwrap();
        fs::write(
            tmp.path.join("VibeArborInternal.noindex/db/store.sqlite"),
            "secret_db_match\n",
        )
        .unwrap();
        fs::write(tmp.path.join("ignored.ign"), "secret_ign_match\n").unwrap();
        fs::write(tmp.path.join("src/a.rs"), "line1\nmatch_me\nmatch_me\n").unwrap();
        fs::write(tmp.path.join("src/b.ts"), "match_me\nother\n").unwrap();
        fs::write(tmp.path.join("src/empty.txt"), "").unwrap();

        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(
                tmp.path.join("src/a.rs"),
                tmp.path.join("src/link_to_a.rs"),
            )
            .unwrap();
        }

        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // grep -x, -L, -s, -I
        let r_grep = eval_c(
            h,
            "grep -x match_me src/a.rs; echo ---; grep -L other src/a.rs src/b.ts; grep -s -I pat missing_file; echo code:$?",
        );
        assert_eq!(r_grep.exit_code, 0);
        assert_eq!(r_grep.stdout, "match_me\nmatch_me\n---\nsrc/a.rs\ncode:2\n");
        assert!(r_grep.stderr.is_empty());

        // rg -e, -m, -t, --hidden, --no-ignore, -u/-uu + security invariants (.git, symlinks, protected DB)
        let r_rg_flags = eval_c(
            h,
            "rg -N -t rs -m 1 -e match_me -e other src",
        );
        assert_eq!(r_rg_flags.exit_code, 0);
        assert_eq!(r_rg_flags.stdout, "src/a.rs:match_me\n");

        let r_rg_uu = eval_c(h, "rg -uu secret_ .");
        assert_eq!(r_rg_uu.exit_code, 0);
        assert!(r_rg_uu.stdout.contains(".hidden.rs"));
        assert!(r_rg_uu.stdout.contains("ignored.ign"));
        assert!(!r_rg_uu.stdout.contains(".git"));
        assert!(!r_rg_uu.stdout.contains("store.sqlite"));
        assert!(!r_rg_uu.stdout.contains("link_to_a.rs"));

        // find AST: -not, -o, -a, parentheses, -empty, -size, -prune, -print0, -type l
        let r_find_ast = eval_c(
            h,
            "find src \\( -name '*.rs' -o -name '*.txt' \\) -not -empty -type f",
        );
        assert_eq!(r_find_ast.exit_code, 0);
        assert_eq!(r_find_ast.stdout, "src/a.rs\n");

        let r_find_empty = eval_c(h, "find . -mindepth 1 -maxdepth 2 -empty");
        assert_eq!(r_find_empty.exit_code, 0);
        assert!(r_find_empty.stdout.contains("./empty_dir\n"));
        assert!(r_find_empty.stdout.contains("src/empty.txt\n"));

        let r_find_prune = eval_c(h, "find . -name .git -prune -o -name 'a.rs' -print");
        assert_eq!(r_find_prune.exit_code, 0);
        assert_eq!(r_find_prune.stdout, "./src/a.rs\n");

        // find -delete safety:
        // 1. Refuses sandbox root
        let r_del_root = eval_c(h, "find . -maxdepth 0 -delete");
        assert_ne!(r_del_root.exit_code, 0);
        assert!(r_del_root.stderr.contains("sandbox root"));
        assert!(tmp.path.exists());

        // 2. Refuses .git root directory
        let r_del_git = eval_c(h, "find . -name .git -delete");
        assert_ne!(r_del_git.exit_code, 0);
        assert!(r_del_git.stderr.contains(".git"));
        assert!(tmp.path.join(".git/config").exists());

        // 3. Refuses protected DB
        let r_del_db = eval_c(h, "find VibeArborInternal.noindex/db -delete");
        assert_ne!(r_del_db.exit_code, 0);
        assert!(tmp.path.join("VibeArborInternal.noindex/db/store.sqlite").exists());

        // 4. Removes symlink itself without deleting target
        #[cfg(unix)]
        {
            let r_del_link = eval_c(h, "find src -type l -delete");
            assert_eq!(r_del_link.exit_code, 0);
            assert!(!tmp.path.join("src/link_to_a.rs").exists());
            assert!(tmp.path.join("src/a.rs").exists());
        }

        // 5. Post-order deletion removes non-empty subdirectory cleanly
        fs::create_dir_all(tmp.path.join("to_del/nested")).unwrap();
        fs::write(tmp.path.join("to_del/nested/file.txt"), "bye").unwrap();
        let r_del_tree = eval_c(h, "find to_del -delete");
        assert_eq!(r_del_tree.exit_code, 0);
        assert!(!tmp.path.join("to_del").exists());

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn track_b_jq_ast_flags_builtins_and_caps() {
        let tmp = TempDir::new("jq_p1b");
        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // --arg, --argjson, -n, object shorthand & constructors
        let r_arg = eval_c(
            h,
            r#"jq -nc --arg name "ada" --argjson cfg '{"n":2}' '{name: $name, cfg: $cfg, n: ($cfg.n + 1)}'"#,
        );
        assert_eq!(r_arg.exit_code, 0, "stderr: {}", r_arg.stderr);
        assert_eq!(r_arg.stdout, "{\"cfg\":{\"n\":2},\"n\":3,\"name\":\"ada\"}\n");

        // -s (slurp) + map + select + sort_by + reverse
        let r_slurp = eval_c(
            h,
            r#"printf '{"k":"b","v":2}\n{"k":"a","v":10}\n{"k":"c","v":5}\n' | jq -sc 'map(select(.v >= 2)) | sort_by(.v) | reverse | map(.k)'"#,
        );
        assert_eq!(r_slurp.exit_code, 0, "stderr: {}", r_slurp.stderr);
        assert_eq!(r_slurp.stdout, "[\"a\",\"c\",\"b\"]\n");

        // to_entries / from_entries / with_entries
        let r_entries = eval_c(
            h,
            r#"echo '{"a":1,"b":2}' | jq -c 'with_entries(.value += 10)'"#,
        );
        assert_eq!(r_entries.exit_code, 0, "stderr: {}", r_entries.stderr);
        assert_eq!(r_entries.stdout, "{\"a\":11,\"b\":12}\n");

        let r_to_from = eval_c(
            h,
            r#"echo '{"x":7}' | jq -c 'to_entries | from_entries'"#,
        );
        assert_eq!(r_to_from.exit_code, 0);
        assert_eq!(r_to_from.stdout, "{\"x\":7}\n");

        // group_by, unique, unique_by
        let r_grp = eval_c(
            h,
            r#"echo '[{"t":"a","v":1},{"t":"b","v":2},{"t":"a","v":3}]' | jq -c 'group_by(.t) | map(length)'"#,
        );
        assert_eq!(r_grp.exit_code, 0, "stderr: {}", r_grp.stderr);
        assert_eq!(r_grp.stdout, "[2,1]\n");

        let r_uniq = eval_c(
            h,
            r#"echo '[3,1,2,1,3]' | jq -c 'unique'; echo '[{"id":2,"n":"b"},{"id":1,"n":"a"},{"id":2,"n":"x"}]' | jq -c 'unique_by(.id) | map(.n)'"#,
        );
        assert_eq!(r_uniq.exit_code, 0);
        assert_eq!(r_uniq.stdout, "[1,2,3]\n[\"a\",\"b\"]\n");

        // del: object keys, nested paths, array indices, items[]
        let r_del = eval_c(
            h,
            r#"echo '{"a":1,"b":{"c":2,"d":3}}' | jq -c 'del(.a, .b.c)'; echo '[10,20,30,40]' | jq -c 'del(.[0], .[2])'; echo '{"items":[{"id":1,"secret":"x"},{"id":2,"secret":"y"}]}' | jq -c 'del(.items[].secret)'"#,
        );
        assert_eq!(r_del.exit_code, 0, "stderr: {}", r_del.stderr);
        assert_eq!(
            r_del.stdout,
            "{\"b\":{\"d\":3}}\n[20,40]\n{\"items\":[{\"id\":1},{\"id\":2}]}\n"
        );

        // join, add, empty, flatten, flatten(depth), reduce, if/elif/else/end
        let r_misc = eval_c(
            h,
            r#"echo '["x",1,null,true]' | jq -r 'join(",")'; echo '[1,2,3,4]' | jq 'add'; echo '1' | jq 'empty'; echo '[[1,[2]],[3]]' | jq -c 'flatten, flatten(1)'; echo '[1,2,3,4]' | jq 'reduce .[] as $x (0; . + $x)'"#,
        );
        assert_eq!(r_misc.exit_code, 0, "stderr: {}", r_misc.stderr);
        assert_eq!(r_misc.stdout, "x,1,,true\n10\n[1,2,3]\n[1,[2],3]\n10\n");

        let r_if = eval_c(
            h,
            r#"echo '[0, 5, 15]' | jq -c 'map(if . == 0 then "zero" elif . < 10 then "small" else "big" end)'"#,
        );
        assert_eq!(r_if.exit_code, 0, "stderr: {}", r_if.stderr);
        assert_eq!(r_if.stdout, "[\"zero\",\"small\",\"big\"]\n");

        // operators: //, and, or, not, ?, slice, arithmetic, comparisons, string builtins
        let r_ops = eval_c(
            h,
            r#"echo '{"a":null,"b":"Hi,There"}' | jq -c '[.a // "fallback", (true and false), (false or true), (false | not), ("bad" | tonumber)?, [10,20,30,40][1:3], (7 % 3), (10 / 2), ("AbC" | ascii_downcase), ("AbC" | ascii_upcase), (.b | split(",")), (.b | startswith("Hi")), (.b | endswith("There")), ({"a":1,"b":2} | contains({"a":1})), ([3,1,2] | min), ([3,1,2] | max)]'"#,
        );
        assert_eq!(r_ops.exit_code, 0, "stderr: {}", r_ops.stderr);
        assert_eq!(
            r_ops.stdout,
            "[\"fallback\",false,true,true,[20,30],1,5,\"abc\",\"ABC\",[\"Hi\",\"There\"],true,true,true,1,3]\n"
        );

        // keys_unsorted, values, -e exit status
        let r_e_fail = eval_c(h, r#"echo 'false' | jq -e '.'"#);
        assert_eq!(r_e_fail.exit_code, 1);
        let r_e_ok = eval_c(h, r#"echo '{"b":1}' | jq -ec 'keys_unsorted, values'"#);
        assert_eq!(r_e_ok.exit_code, 0);
        assert_eq!(r_e_ok.stdout, "[\"b\"]\n{\"b\":1}\n");

        // Error cases (zero panics): bad syntax, invalid JSON, division by zero, bad --argjson
        assert_eq!(eval_c(h, r#"echo '{}' | jq 'if . then'"#).exit_code, 3);
        assert_eq!(eval_c(h, r#"echo '{bad' | jq '.'"#).exit_code, 4);
        assert_eq!(eval_c(h, r#"echo '1' | jq '. / 0'"#).exit_code, 5);
        assert_eq!(eval_c(h, r#"jq -n --argjson x 'nope' '$x'"#).exit_code, 2);

        // Depth cap (`MAX_DEPTH = 64`), item cap (`MAX_OUTPUT_ITEMS = 100_000`), byte cap (`MAX_OUTPUT_BYTES = 64 MiB`), interrupt
        let deep_parens = format!("{}1{}", "(".repeat(80), ")".repeat(80));
        let sandbox = SandboxPolicy::from_session_init(&tmp.path, &BTreeMap::new());
        let flag = AtomicBool::new(false);
        let (code_depth, _, err_depth) =
            jq::run_jq(&[deep_parens], "null", &tmp.path, &sandbox, &flag);
        assert_eq!(code_depth, 3);
        assert!(err_depth.contains("depth"));

        // Direct item cap via `.[] | .[] | .[]` on nested arrays (50 * 50 * 50 = 125_000 > 100_000)
        let inner_50 = format!("[{}]", vec!["1"; 50].join(","));
        let mid_2500 = format!("[{}]", vec![inner_50.as_str(); 50].join(","));
        let outer_125k = format!("[{}]", vec![mid_2500.as_str(); 50].join(","));
        let (code_items2, _, err_items2) = jq::run_jq(
            &[".[] | .[] | .[]".to_string()],
            &outer_125k,
            &tmp.path,
            &sandbox,
            &flag,
        );
        assert_eq!(code_items2, 5);
        assert!(err_items2.contains("output item limit exceeded"), "got: {err_items2}");

        // Byte cap: `"a" * 70000000` > 64 MiB
        let (code_bytes, _, err_bytes) = jq::run_jq(
            &["-n".to_string(), r#""a" * 70000000"#.to_string()],
            "",
            &tmp.path,
            &sandbox,
            &flag,
        );
        assert_eq!(code_bytes, 5);
        assert!(err_bytes.contains("output byte limit exceeded"), "got: {err_bytes}");

        // Interrupt flag check
        flag.store(true, Ordering::SeqCst);
        let (code_int, _, err_int) =
            jq::run_jq(&[".".to_string()], "1", &tmp.path, &sandbox, &flag);
        assert_eq!(code_int, 130);
        assert!(err_int.contains("Interrupted"));

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn track_b_p2_crypto_sha256_and_base64() {
        let tmp = TempDir::new("p2_crypto");
        fs::create_dir_all(tmp.path.join("VibeArborInternal.noindex/db")).unwrap();
        fs::write(tmp.path.join("VibeArborInternal.noindex/db/s.sqlite"), "secret").unwrap();
        fs::write(tmp.path.join("empty.txt"), b"").unwrap();
        fs::write(tmp.path.join("abc.txt"), b"abc").unwrap();
        // > 64 KiB file to verify multi-chunk streaming SHA-256
        let large = vec![b'x'; 150_000];
        fs::write(tmp.path.join("large.bin"), &large).unwrap();
        let expected_large = crypto_utils::sha256_hex(&large);

        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // NIST test vectors
        let r_empty = eval_c(h, "sha256sum empty.txt");
        assert_eq!(r_empty.exit_code, 0);
        assert_eq!(
            r_empty.stdout,
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855  empty.txt\n"
        );

        let r_abc = eval_c(h, "printf 'abc' | sha256sum");
        assert_eq!(r_abc.exit_code, 0);
        assert_eq!(
            r_abc.stdout,
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad  -\n"
        );

        let r_shasum = eval_c(h, "shasum -a 256 abc.txt large.bin");
        assert_eq!(r_shasum.exit_code, 0);
        assert_eq!(
            r_shasum.stdout,
            format!(
                "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad  abc.txt\n{expected_large}  large.bin\n"
            )
        );
        assert_eq!(eval_c(h, "shasum -a 512 abc.txt").exit_code, 2);

        // -c check pass and fail
        fs::write(
            tmp.path.join("sums.txt"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad  abc.txt\n",
        )
        .unwrap();
        let r_chk_ok = eval_c(h, "sha256sum -c sums.txt");
        assert_eq!(r_chk_ok.exit_code, 0);
        assert_eq!(r_chk_ok.stdout, "abc.txt: OK\n");

        fs::write(
            tmp.path.join("bad_sums.txt"),
            "0000000000000000000000000000000000000000000000000000000000000000  abc.txt\n",
        )
        .unwrap();
        let r_chk_bad = eval_c(h, "sha256sum -c bad_sums.txt");
        assert_eq!(r_chk_bad.exit_code, 1);
        assert!(r_chk_bad.stdout.contains("abc.txt: FAILED"));

        // Sandbox escape & protected DB refusal
        let r_esc = eval_c(h, "sha256sum /etc/passwd");
        assert_ne!(r_esc.exit_code, 0);
        assert!(r_esc.stderr.contains("Access denied"));
        let r_db = eval_c(h, "sha256sum VibeArborInternal.noindex/db/s.sqlite");
        assert_ne!(r_db.exit_code, 0);
        assert!(r_db.stderr.contains("Access denied"));

        // base64: binary roundtrip + UTF-8 + wrap flags + invalid input error
        let raw_bin: Vec<u8> = (0..=255).collect();
        let enc_76 = crypto_utils::base64_encode(&raw_bin, 76);
        assert!(enc_76.lines().all(|l| l.len() <= 76));
        let dec_bin = crypto_utils::base64_decode(&enc_76, false).unwrap();
        assert_eq!(dec_bin, raw_bin);

        let r_b64_w4 = eval_c(h, "printf 'hello world!' | base64 -w 4");
        assert_eq!(r_b64_w4.exit_code, 0);
        assert_eq!(r_b64_w4.stdout, "aGVs\nbG8g\nd29y\nbGQh\n");

        let r_b64_rt = eval_c(h, "printf 'héllo 🌍' | base64 -w 0 | base64 -d");
        assert_eq!(r_b64_rt.exit_code, 0);
        assert_eq!(r_b64_rt.stdout, "héllo 🌍");

        let r_b64_bad = eval_c(h, "printf 'not!valid' | base64 -d");
        assert_eq!(r_b64_bad.exit_code, 1);
        assert!(r_b64_bad.stderr.contains("invalid input"));

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn track_b_p2_text_utils_nl_tac_rev_paste_comm() {
        let tmp = TempDir::new("p2_text");
        fs::write(tmp.path.join("a.txt"), "alpha\nbeta\ngamma\n").unwrap();
        fs::write(tmp.path.join("b.txt"), "beta\ndelta\ngamma\n").unwrap();
        fs::write(tmp.path.join("s1.txt"), "a\nb\nc\n").unwrap();
        fs::write(tmp.path.join("s2.txt"), "b\nc\nd\n").unwrap();

        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // nl: -b a / -b t, -s, -w, -n rz / ln
        let r_nl = eval_c(h, "printf 'one\\n\\ntwo\\n' | nl -b t -w 3 -n rz -s ': '");
        assert_eq!(r_nl.exit_code, 0);
        assert_eq!(r_nl.stdout, "001: one\n   : \n002: two\n");

        let r_nl_all = eval_c(h, "printf 'one\\n\\ntwo\\n' | nl -b a -w 2 -n ln -s '|'");
        assert_eq!(r_nl_all.exit_code, 0);
        assert_eq!(r_nl_all.stdout, "1 |one\n2 |\n3 |two\n");

        assert_eq!(eval_c(h, "echo x | nl -w 999").exit_code, 2);

        // tac
        let r_tac = eval_c(h, "tac a.txt");
        assert_eq!(r_tac.exit_code, 0);
        assert_eq!(r_tac.stdout, "gamma\nbeta\nalpha\n");

        // rev (UTF-8 safe)
        let r_rev = eval_c(h, "printf 'ab\\nhéllo 🌍\\n' | rev");
        assert_eq!(r_rev.exit_code, 0);
        assert_eq!(r_rev.stdout, "ba\n🌍 olléh\n");

        // paste: parallel, -d, -s, and `paste - -`
        let r_paste = eval_c(h, "paste -d ',' s1.txt s2.txt");
        assert_eq!(r_paste.exit_code, 0);
        assert_eq!(r_paste.stdout, "a,b\nb,c\nc,d\n");

        let r_paste_serial = eval_c(h, "paste -s -d ':' s1.txt");
        assert_eq!(r_paste_serial.exit_code, 0);
        assert_eq!(r_paste_serial.stdout, "a:b:c\n");

        let r_paste_pair = eval_c(h, "printf '1\\n2\\n3\\n4\\n' | paste - -");
        assert_eq!(r_paste_pair.exit_code, 0);
        assert_eq!(r_paste_pair.stdout, "1\t2\n3\t4\n");

        // comm: full and -12 / -3
        let r_comm = eval_c(h, "comm s1.txt s2.txt");
        assert_eq!(r_comm.exit_code, 0);
        assert_eq!(r_comm.stdout, "a\n\t\tb\n\t\tc\n\td\n");

        let r_comm_only_both = eval_c(h, "comm -12 s1.txt s2.txt");
        assert_eq!(r_comm_only_both.exit_code, 0);
        assert_eq!(r_comm_only_both.stdout, "b\nc\n");

        let r_comm_diff = eval_c(h, "comm -3 s1.txt s2.txt");
        assert_eq!(r_comm_diff.exit_code, 0);
        assert_eq!(r_comm_diff.stdout, "a\n\td\n");

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn track_b_p2_fs_du_tree_file_and_identity_dups() {
        let tmp = TempDir::new("p2_fs");
        fs::create_dir_all(tmp.path.join("sub")).unwrap();
        fs::create_dir_all(tmp.path.join(".git")).unwrap();
        fs::create_dir_all(tmp.path.join("VibeArborInternal.noindex/db")).unwrap();

        fs::write(tmp.path.join("sub/data.txt"), vec![b'a'; 2048]).unwrap();
        fs::write(tmp.path.join("hello.txt"), b"hello world\n").unwrap();
        fs::write(tmp.path.join(".hidden"), b"hidden\n").unwrap();
        fs::write(tmp.path.join(".git/HEAD"), b"ref: refs/heads/main\n").unwrap();
        fs::write(
            tmp.path.join("VibeArborInternal.noindex/db/store.sqlite"),
            b"SQLite format 3\0internal",
        )
        .unwrap();

        // Binary magic samples for `file`
        fs::write(tmp.path.join("img.png"), b"\x89PNG\r\n\x1a\nrest").unwrap();
        fs::write(tmp.path.join("doc.pdf"), b"%PDF-1.7\n").unwrap();
        fs::write(tmp.path.join("mod.wasm"), b"\0asm\x01\0\0\0").unwrap();
        fs::write(tmp.path.join("utf8.txt"), "café ☕\n".as_bytes()).unwrap();
        fs::write(tmp.path.join("data.json"), br#"{"ok":true}"#).unwrap();
        fs::write(tmp.path.join("bin.dat"), b"\x01\x02\x00\xff").unwrap();

        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(tmp.path.join("sub/data.txt"), tmp.path.join("sub/link.txt"))
                .unwrap();
        }

        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // du: skip symlinks and protected DB; verify -s, -b, -d
        let r_du_sub = eval_c(h, "du -sb sub");
        assert_eq!(r_du_sub.exit_code, 0, "stderr: {}", r_du_sub.stderr);
        assert_eq!(r_du_sub.stdout, "2048\tsub\n");

        let r_du_all = eval_c(h, "du -d 1 .");
        assert_eq!(r_du_all.exit_code, 0);
        assert!(!r_du_all.stdout.contains("VibeArborInternal.noindex/db"));
        assert_ne!(eval_c(h, "du VibeArborInternal.noindex/db").exit_code, 0);
        assert_ne!(eval_c(h, "du /etc").exit_code, 0);

        // tree: skip .git, symlinks, protected DB; verify -L, -a, -d
        let r_tree = eval_c(h, "tree");
        assert_eq!(r_tree.exit_code, 0, "stderr: {}", r_tree.stderr);
        assert!(r_tree.stdout.contains("sub\n"));
        assert!(r_tree.stdout.contains("data.txt\n"));
        assert!(!r_tree.stdout.contains(".git"));
        assert!(!r_tree.stdout.contains(".hidden"));
        assert!(!r_tree.stdout.contains("link.txt"));
        assert!(!r_tree.stdout.contains("store.sqlite"));

        let r_tree_a = eval_c(h, "tree -a -L 1");
        assert_eq!(r_tree_a.exit_code, 0);
        assert!(r_tree_a.stdout.contains(".hidden"));
        assert!(!r_tree_a.stdout.contains(".git"));
        assert!(!r_tree_a.stdout.contains("data.txt"));

        let r_tree_d = eval_c(h, "tree -d");
        assert_eq!(r_tree_d.exit_code, 0);
        assert!(r_tree_d.stdout.contains("sub"));
        assert!(!r_tree_d.stdout.contains("hello.txt"));

        // file: magic bytes & text heuristics
        let r_file = eval_c(
            h,
            "file img.png doc.pdf mod.wasm hello.txt utf8.txt data.json bin.dat sub",
        );
        assert_eq!(r_file.exit_code, 0, "stderr: {}", r_file.stderr);
        assert!(r_file.stdout.contains("img.png: PNG image data\n"));
        assert!(r_file.stdout.contains("doc.pdf: PDF document\n"));
        assert!(r_file.stdout.contains("mod.wasm: WebAssembly (wasm) binary module\n"));
        assert!(r_file.stdout.contains("hello.txt: ASCII text\n"));
        assert!(r_file.stdout.contains("utf8.txt: UTF-8 Unicode text\n"));
        assert!(r_file.stdout.contains("data.json: JSON text data\n"));
        assert!(r_file.stdout.contains("bin.dat: data\n"));
        assert!(r_file.stdout.contains("sub: directory\n"));

        assert_ne!(eval_c(h, "file /etc/passwd").exit_code, 0);

        // Identity FD duplications: `1>&1`, `>&1`, `2>&2`
        let r_id1 = eval_c(h, "echo hello 1>&1");
        assert_eq!(r_id1.exit_code, 0, "stderr: {}", r_id1.stderr);
        assert_eq!(r_id1.stdout, "hello\n");
        assert_eq!(r_id1.stderr, "");

        let r_id1_file = eval_c(h, "echo saved > id_out.txt 1>&1 && cat id_out.txt");
        assert_eq!(r_id1_file.exit_code, 0);
        assert_eq!(r_id1_file.stdout, "saved\n");

        let r_id2 = eval_c(h, "ls missing_identity_test 2>&2");
        assert_ne!(r_id2.exit_code, 0);
        assert!(r_id2.stdout.is_empty());
        assert!(!r_id2.stderr.is_empty());

        let r_id2_file = eval_c(h, "ls missing_identity_test 2> id_err.txt 2>&2; cat id_err.txt");
        assert_eq!(r_id2_file.exit_code, 0);
        assert!(!r_id2_file.stdout.is_empty());

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn track_b_security_review_fixes_regression() {
        let tmp = TempDir::new("sec_fixes");
        fs::create_dir_all(tmp.path.join(".git/objects/pack")).unwrap();
        fs::write(tmp.path.join(".git/HEAD"), b"ref: refs/heads/main\n").unwrap();
        fs::write(tmp.path.join(".git/objects/pack/dummy"), b"pack").unwrap();

        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // Blocking #1: unbounded array-index assignment in jq fails cleanly without OOM
        let r_jq_oom = eval_c(h, "echo '[]' | jq '.[1000000000] = 1'");
        assert_ne!(r_jq_oom.exit_code, 0);
        assert!(
            r_jq_oom.stderr.contains("exceeds maximum"),
            "unexpected stderr: {}",
            r_jq_oom.stderr
        );

        let r_jq_ok = eval_c(h, "echo '[1]' | jq '.[3] = 4'");
        assert_eq!(r_jq_ok.exit_code, 0, "stderr: {}", r_jq_ok.stderr);
        assert_eq!(r_jq_ok.stdout, "[\n  1,\n  null,\n  null,\n  4\n]\n");

        // Minor #3: seq i128::MIN / i128::MAX subtraction does not overflow/panic
        let r_seq_min_max = eval_c(
            h,
            &format!("seq {} 1 {}", i128::MIN, i128::MAX),
        );
        assert_ne!(r_seq_min_max.exit_code, 0);
        assert!(r_seq_min_max.stderr.contains("exceeds maximum"));

        let r_seq_max_min = eval_c(
            h,
            &format!("seq {} -1 {}", i128::MAX, i128::MIN),
        );
        assert_ne!(r_seq_max_min.exit_code, 0);
        assert!(r_seq_max_min.stderr.contains("exceeds maximum"));

        // Minor #4: find .git/HEAD -delete and find .git/objects -delete are refused
        let r_find_git_head = eval_c(h, "find .git/HEAD -delete");
        assert_ne!(r_find_git_head.exit_code, 0);
        assert!(r_find_git_head.stderr.contains(".git"));
        assert!(tmp.path.join(".git/HEAD").exists());

        let r_find_git_obj = eval_c(h, "find .git/objects -delete");
        assert_ne!(r_find_git_obj.exit_code, 0);
        assert!(r_find_git_obj.stderr.contains(".git"));
        assert!(tmp.path.join(".git/objects/pack/dummy").exists());

        // Minor #5: sha256sum -c rejects oversized manifest (> 64 MiB)
        let big_manifest = tmp.path.join("huge.sha256");
        let f = fs::File::create(&big_manifest).unwrap();
        f.set_len(64 * 1024 * 1024 + 1).unwrap();
        let r_sha_big = eval_c(h, "sha256sum -c huge.sha256");
        assert_ne!(r_sha_big.exit_code, 0);
        assert!(
            r_sha_big.stderr.contains("exceeds maximum size"),
            "unexpected stderr: {}",
            r_sha_big.stderr
        );

        // Minor #7: deep nesting in find ((( and parser $(( / $( returns clean error without stack overflow
        let deep_find = format!(
            "find . {} -name foo {}",
            vec!["'('"; 70].join(" "),
            vec!["')'"; 70].join(" ")
        );
        let r_find_deep = eval_c(h, &deep_find);
        assert_ne!(r_find_deep.exit_code, 0);
        assert!(
            r_find_deep.stderr.contains("nesting depth"),
            "unexpected find stderr: {}",
            r_find_deep.stderr
        );

        let deep_arith = format!(
            "echo {}{}",
            "$((".repeat(70),
            "1".to_string() + &"))".repeat(70)
        );
        let r_arith_deep = eval_c(h, &deep_arith);
        assert_ne!(r_arith_deep.exit_code, 0);
        assert!(
            r_arith_deep.stderr.contains("nesting depth"),
            "unexpected arith stderr: {}",
            r_arith_deep.stderr
        );

        let deep_subst = format!(
            "echo {}{}",
            "$(".repeat(70),
            "echo ok".to_string() + &")".repeat(70)
        );
        let r_subst_deep = eval_c(h, &deep_subst);
        assert_ne!(r_subst_deep.exit_code, 0);
        assert!(
            r_subst_deep.stderr.contains("nesting depth"),
            "unexpected subst stderr: {}",
            r_subst_deep.stderr
        );

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn polish_r1_grep_long_options_and_unrecognized_flag() {
        let tmp = TempDir::new("grep_long_opts");
        fs::create_dir_all(tmp.path.join("src")).unwrap();
        fs::create_dir_all(tmp.path.join("node_modules/pkg")).unwrap();
        fs::create_dir_all(tmp.path.join("dist")).unwrap();

        fs::write(tmp.path.join("src/app.rs"), "needle in rust\n").unwrap();
        fs::write(tmp.path.join("src/app.ts"), "needle in ts\n").unwrap();
        fs::write(tmp.path.join("src/skip.rs"), "needle ignored\n").unwrap();
        fs::write(tmp.path.join("node_modules/pkg/dep.rs"), "needle in dep\n").unwrap();
        fs::write(tmp.path.join("dist/bundle.rs"), "needle in dist\n").unwrap();
        fs::write(tmp.path.join("src/bin.rs"), b"needle\0binary\n").unwrap();

        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // Repeatable --include / --exclude / --exclude-dir (both space and `=` forms)
        let r_inc = eval_c(
            h,
            "grep -r --extended-regexp --binary-files=without-match --include='*.rs' --include '*.ts' --exclude='skip.*' --exclude-dir node_modules --exclude-dir=dist needle .",
        );
        assert_eq!(r_inc.exit_code, 0, "stderr: {}", r_inc.stderr);
        assert!(r_inc.stdout.contains("src/app.rs:needle in rust"));
        assert!(r_inc.stdout.contains("src/app.ts:needle in ts"));
        assert!(!r_inc.stdout.contains("skip.rs"));
        assert!(!r_inc.stdout.contains("node_modules"));
        assert!(!r_inc.stdout.contains("dist/bundle.rs"));
        assert!(!r_inc.stdout.contains("bin.rs"));

        // Non-stdin explicit file targets also obey --include / --exclude
        let r_explicit = eval_c(
            h,
            "grep --include='*.ts' needle src/app.rs src/app.ts",
        );
        assert_eq!(r_explicit.exit_code, 0, "stderr: {}", r_explicit.stderr);
        assert_eq!(r_explicit.stdout, "needle in ts\n");

        // Unrecognized `--...` option reports `grep: unrecognized option`, not `invalid option -- '-'`
        let r_bad = eval_c(h, "grep --bogus-flag needle src/app.rs");
        assert_eq!(r_bad.exit_code, 2);
        assert_eq!(r_bad.stderr, "grep: unrecognized option '--bogus-flag'\n");

        let r_missing_val = eval_c(h, "grep --include");
        assert_eq!(r_missing_val.exit_code, 2);
        assert!(r_missing_val.stderr.contains("--include"));

        // m1: trailing '/' on --exclude-dir and path-relative globs containing '/'
        fs::create_dir_all(tmp.path.join("other")).unwrap();
        fs::write(tmp.path.join("other/extra.rs"), "needle in other\n").unwrap();
        let r_m1 = eval_c(
            h,
            "grep -r --exclude-dir=node_modules/ --include='src/*.rs' needle .",
        );
        assert_eq!(r_m1.exit_code, 0, "stderr: {}", r_m1.stderr);
        assert!(r_m1.stdout.contains("src/app.rs:needle in rust"));
        assert!(!r_m1.stdout.contains("other/extra.rs"));
        assert!(!r_m1.stdout.contains("node_modules"));

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn polish_r2_posix_character_classes_across_tools() {
        let tmp = TempDir::new("posix_classes");
        fs::write(
            tmp.path.join("sample.txt"),
            "abc\n123\nA1_\n\t \n!@#\n0fF\n",
        )
        .unwrap();

        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // grep: digit, alpha, xdigit, blank, punct, word, negated, and -i with [:lower:]/[:upper:]
        let r_digit = eval_c(h, "grep '^[[:digit:]]+$' sample.txt");
        assert_eq!(r_digit.exit_code, 0, "stderr: {}", r_digit.stderr);
        assert_eq!(r_digit.stdout, "123\n");

        let r_xdigit = eval_c(h, "grep '^[[:xdigit:]]+$' sample.txt");
        assert_eq!(r_xdigit.exit_code, 0);
        assert_eq!(r_xdigit.stdout, "abc\n123\n0fF\n");

        let r_blank = eval_c(h, "grep '^[[:blank:]]+$' sample.txt");
        assert_eq!(r_blank.exit_code, 0);
        assert_eq!(r_blank.stdout, "\t \n");

        let r_punct = eval_c(h, "grep '^[[:punct:]]+$' sample.txt");
        assert_eq!(r_punct.exit_code, 0);
        assert_eq!(r_punct.stdout, "!@#\n");

        let r_word = eval_c(h, "grep '^[[:word:]]+$' sample.txt");
        assert_eq!(r_word.exit_code, 0);
        assert_eq!(r_word.stdout, "abc\n123\nA1_\n0fF\n");

        let r_lower_ci = eval_c(h, "printf 'ABC\\n' | grep -i '^[[:lower:]]+$'");
        assert_eq!(r_lower_ci.exit_code, 0);
        assert_eq!(r_lower_ci.stdout, "ABC\n");

        let r_upper_ci = eval_c(h, "printf 'abc\\n' | grep -i '^[[:upper:]]+$'");
        assert_eq!(r_upper_ci.exit_code, 0);
        assert_eq!(r_upper_ci.stdout, "abc\n");

        let r_neg = eval_c(h, "printf 'a1\\n' | grep '[^[:digit:]]'");
        assert_eq!(r_neg.exit_code, 0);

        // Additional POSIX classes: alnum, ascii, cntrl, graph, print, space
        assert_eq!(eval_c(h, "printf 'a1\\n' | grep '^[[:alnum:]]+$'").exit_code, 0);
        assert_eq!(eval_c(h, "printf 'a1\\n' | grep '^[[:ascii:]]+$'").exit_code, 0);
        assert_eq!(eval_c(h, "printf '\\x01\\n' | grep '^[[:cntrl:]]+$'").exit_code, 0);
        assert_eq!(eval_c(h, "printf 'a!\\n' | grep '^[[:graph:]]+$'").exit_code, 0);
        assert_eq!(eval_c(h, "printf 'a !\\n' | grep '^[[:print:]]+$'").exit_code, 0);
        assert_eq!(eval_c(h, "printf ' \\t\\n' | grep '^[[:space:]]+$'").exit_code, 0);

        // sed (CaptureCompiler)
        let r_sed = eval_c(h, "printf 'foo 123 bar\\n' | sed -E 's/([[:alpha:]]+) ([[:digit:]]+)/\\2:\\1/'");
        assert_eq!(r_sed.exit_code, 0, "stderr: {}", r_sed.stderr);
        assert_eq!(r_sed.stdout, "123:foo bar\n");

        // awk (Thompson NFA)
        let r_awk = eval_c(h, "printf 'abc\\n123\\n' | awk '/^[[:digit:]]+$/ { print \"NUM:\" $0 }'");
        assert_eq!(r_awk.exit_code, 0, "stderr: {}", r_awk.stderr);
        assert_eq!(r_awk.stdout, "NUM:123\n");

        // rg (Thompson NFA)
        let r_rg = eval_c(h, "rg '^[[:digit:]]+$' sample.txt");
        assert_eq!(r_rg.exit_code, 0, "stderr: {}", r_rg.stderr);
        assert_eq!(r_rg.stdout, "2:123\n");

        // [:bogus:] must return an error across grep, sed, awk, and rg (never silently fail)
        let err_grep = eval_c(h, "grep '[[:bogus:]]' sample.txt");
        assert_ne!(err_grep.exit_code, 0);
        assert!(err_grep.stderr.contains("invalid character class '[:bogus:]'"), "grep stderr: {}", err_grep.stderr);

        let err_sed = eval_c(h, "printf 'x\\n' | sed 's/[[:bogus:]]/y/'");
        assert_ne!(err_sed.exit_code, 0);
        assert!(err_sed.stderr.contains("invalid character class '[:bogus:]'"), "sed stderr: {}", err_sed.stderr);

        let err_awk = eval_c(h, "printf 'x\\n' | awk '/[[:bogus:]]/ { print }'");
        assert_ne!(err_awk.exit_code, 0);
        assert!(err_awk.stderr.contains("invalid character class '[:bogus:]'"), "awk stderr: {}", err_awk.stderr);

        let err_rg = eval_c(h, "rg '[[:bogus:]]' sample.txt");
        assert_ne!(err_rg.exit_code, 0);
        assert!(err_rg.stderr.contains("invalid character class '[:bogus:]'"), "rg stderr: {}", err_rg.stderr);

        let err_unclosed = eval_c(h, "grep '[[:alpha]' sample.txt");
        assert_ne!(err_unclosed.exit_code, 0);
        assert!(err_unclosed.stderr.contains("unclosed POSIX character class"), "unclosed stderr: {}", err_unclosed.stderr);

        // M3: sed BRE compound POSIX classes (`[[:digit:]|]`, `[[:alpha:](]`) match sed -E
        let r_sed_bre_pipe = eval_c(h, "printf '1|a\\n' | sed 's/[[:digit:]|]/X/g'");
        let r_sed_ere_pipe = eval_c(h, "printf '1|a\\n' | sed -E 's/[[:digit:]|]/X/g'");
        assert_eq!(r_sed_bre_pipe.exit_code, 0, "stderr: {}", r_sed_bre_pipe.stderr);
        assert_eq!(r_sed_bre_pipe.stdout, "XXa\n");
        assert_eq!(r_sed_bre_pipe.stdout, r_sed_ere_pipe.stdout);

        let r_sed_bre_paren = eval_c(h, "printf 'a(b\\n' | sed 's/[[:alpha:](]/X/g'");
        let r_sed_ere_paren = eval_c(h, "printf 'a(b\\n' | sed -E 's/[[:alpha:](]/X/g'");
        assert_eq!(r_sed_bre_paren.exit_code, 0, "stderr: {}", r_sed_bre_paren.stderr);
        assert_eq!(r_sed_bre_paren.stdout, "XXX\n");
        assert_eq!(r_sed_bre_paren.stdout, r_sed_ere_paren.stdout);

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn polish_rg_no_ignore_and_unrestricted_flags() {
        let tmp = TempDir::new("rg_no_ignore");
        fs::create_dir_all(tmp.path.join("ignored_dir")).unwrap();
        fs::create_dir_all(tmp.path.join("dist")).unwrap();
        fs::create_dir_all(tmp.path.join("build_out")).unwrap();
        fs::create_dir_all(tmp.path.join(".hidden_ignored")).unwrap();
        fs::create_dir_all(tmp.path.join(".git/hooks")).unwrap();
        fs::create_dir_all(tmp.path.join("VibeArborInternal.noindex/db")).unwrap();

        fs::write(tmp.path.join(".gitignore"), "ignored_dir/\ndist\n/build_out\n.hidden_ignored/\n").unwrap();
        fs::write(tmp.path.join("visible.txt"), "motif\n").unwrap();
        fs::write(tmp.path.join("ignored_dir/match.txt"), "motif\n").unwrap();
        fs::write(tmp.path.join("dist/bundle.ts"), "motif\n").unwrap();
        fs::write(tmp.path.join("build_out/out.ts"), "motif\n").unwrap();
        fs::write(tmp.path.join(".hidden_ignored/match.txt"), "motif\n").unwrap();
        fs::write(tmp.path.join(".git/secret.txt"), "motif\n").unwrap();
        fs::create_dir_all(tmp.path.join("nested_case/.GIT")).unwrap();
        fs::write(tmp.path.join("nested_case/.GIT/secret.txt"), "motif\n").unwrap();
        fs::write(tmp.path.join("VibeArborInternal.noindex/db/db.txt"), "motif\n").unwrap();

        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(tmp.path.join("visible.txt"), tmp.path.join("sym_link.txt"))
                .unwrap();
        }

        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // Default rg skips gitignored dirs and hidden dirs
        let r_def = eval_c(h, "rg -l motif .");
        assert_eq!(r_def.exit_code, 0, "stderr: {}", r_def.stderr);
        assert_eq!(r_def.stdout, "visible.txt\n");

        // --no-ignore, --no-ignore-vcs, -u, --unrestricted, and flag placed after path
        for cmd in [
            "rg --no-ignore -l motif .",
            "rg --no-ignore-vcs -l motif .",
            "rg -u -l motif .",
            "rg --unrestricted -l motif .",
            "rg -l motif . --no-ignore",
        ] {
            let r = eval_c(h, cmd);
            assert_eq!(r.exit_code, 0, "cmd `{cmd}` stderr: {}", r.stderr);
            assert!(r.stdout.contains("ignored_dir/match.txt\n"), "cmd `{cmd}` stdout: {}", r.stdout);
            assert!(r.stdout.contains("dist/bundle.ts\n"), "cmd `{cmd}` stdout: {}", r.stdout);
            assert!(r.stdout.contains("build_out/out.ts\n"), "cmd `{cmd}` stdout: {}", r.stdout);
            assert!(!r.stdout.contains(".hidden_ignored"), "cmd `{cmd}` stdout: {}", r.stdout);
            assert!(!r.stdout.contains(".git"), "cmd `{cmd}` stdout: {}", r.stdout);
            assert!(!r.stdout.contains("VibeArborInternal.noindex"), "cmd `{cmd}` stdout: {}", r.stdout);
            assert!(!r.stdout.contains("sym_link.txt"), "cmd `{cmd}` stdout: {}", r.stdout);
        }

        // -uu, --unrestricted --unrestricted, and --no-ignore --hidden find hidden ignored files while still guarding .git/symlinks/DB
        for cmd in [
            "rg -uu -l motif .",
            "rg --unrestricted --unrestricted -l motif .",
            "rg --no-ignore --hidden -l motif .",
        ] {
            let r = eval_c(h, cmd);
            assert_eq!(r.exit_code, 0, "cmd `{cmd}` stderr: {}", r.stderr);
            assert!(r.stdout.contains("ignored_dir/match.txt\n"), "cmd `{cmd}` stdout: {}", r.stdout);
            assert!(r.stdout.contains(".hidden_ignored/match.txt\n"), "cmd `{cmd}` stdout: {}", r.stdout);
            assert!(!r.stdout.contains(".git"), "cmd `{cmd}` leaked .git: {}", r.stdout);
            assert!(!r.stdout.contains(".GIT"), "cmd `{cmd}` leaked .GIT: {}", r.stdout);
            assert!(!r.stdout.contains("VibeArborInternal.noindex"), "cmd `{cmd}` leaked DB: {}", r.stdout);
            assert!(!r.stdout.contains("sym_link.txt"), "cmd `{cmd}` leaked symlink: {}", r.stdout);
        }

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn polish_case_esac_and_arith_pow() {
        let tmp = TempDir::new("case_and_pow");
        fs::write(tmp.path.join("foo.txt"), "x\n").unwrap();
        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // Basic case, alternation `|`, optional leading `(`, empty arm, omitted `;;` before esac
        let r_basic = eval_c(
            h,
            "for x in /api/users /v2/items empty last; do
               case \"$x\" in
                 (/api/* | /v2/*) echo \"hit:$x\" ;;
                 empty) ;;
                 last) echo \"tail\"
               esac
             done",
        );
        assert_eq!(r_basic.exit_code, 0, "stderr: {}", r_basic.stderr);
        assert_eq!(r_basic.stdout, "hit:/api/users\nhit:/v2/items\ntail\n");

        // No matching arm returns exit code 0
        let r_nomatch = eval_c(h, "false; case nope in a) echo a ;; b) echo b ;; esac");
        assert_eq!(r_nomatch.exit_code, 0);
        assert_eq!(r_nomatch.stdout, "");

        // Quoted metacharacters match literally while unquoted match as glob; subject has no pathname globbing
        let r_quote = eval_c(
            h,
            "p='a*'; s='*';
             case abc in \"$p\") echo q ;; $p) echo uq ;; esac
             case 'a*' in \"$p\") echo qlit ;; esac
             case \"$s\" in foo.txt) echo globbed_subj ;; '*') echo lit_subj ;; esac
             case 'a\\b' in 'a\\b') echo bs ;; esac",
        );
        assert_eq!(r_quote.exit_code, 0, "stderr: {}", r_quote.stderr);
        assert_eq!(r_quote.stdout, "uq\nqlit\nlit_subj\nbs\n");

        // Nested case + loop break/continue + compound redirection
        let r_nested = eval_c(
            h,
            "for i in 1 2 3 4; do
               case \"$i\" in
                 1) continue ;;
                 2)
                   case ok in
                     ok) echo \"nested:$i\" ;;
                   esac
                   ;;
                 3) break ;;
                 *) echo \"after:$i\" ;;
               esac
               echo \"end:$i\"
             done > case_out.txt && cat case_out.txt",
        );
        assert_eq!(r_nested.exit_code, 0, "stderr: {}", r_nested.stderr);
        assert_eq!(r_nested.stdout, "nested:2\nend:2\n");

        // Deeply nested case hits parser recursion limit cleanly
        let deep_case = format!(
            "{}echo ok{}",
            "case a in a) ".repeat(70),
            " ;; esac".repeat(70)
        );
        let r_deep = eval_c(h, &deep_case);
        assert_ne!(r_deep.exit_code, 0);
        assert!(r_deep.stderr.contains("nesting depth"), "stderr: {}", r_deep.stderr);

        // Arithmetic exponentiation `**`
        let r_pow = eval_c(
            h,
            "echo $((2**10)) $((2**3**2)) $((2**0)) $((0**0)) $((-2**2)) $(((-2)**2)) $((-(2**2))) $((2 * 3 ** 2)) $((0 ? 2**-1 : 7))",
        );
        assert_eq!(r_pow.exit_code, 0, "stderr: {}", r_pow.stderr);
        assert_eq!(r_pow.stdout, "1024 512 1 1 4 4 -4 18 7\n");

        let r_neg_exp = eval_c(h, "echo $((2**-1))");
        assert_ne!(r_neg_exp.exit_code, 0);
        assert!(r_neg_exp.stderr.contains("exponent less than 0"), "stderr: {}", r_neg_exp.stderr);

        // Large exponent wraps cleanly in O(log e) without panic or hang
        let r_wrap = eval_c(h, "echo $((3**100))");
        assert_eq!(r_wrap.exit_code, 0, "stderr: {}", r_wrap.stderr);

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn polish_git_hooks_write_hardening_allows_git_reads() {
        let tmp = TempDir::new("git_hooks_hardening");
        fs::create_dir_all(tmp.path.join(".git/hooks")).unwrap();
        fs::create_dir_all(tmp.path.join(".git/refs/heads")).unwrap();
        fs::create_dir_all(tmp.path.join("subrepo/.git/hooks")).unwrap();
        fs::write(tmp.path.join(".git/HEAD"), "ref: refs/heads/main\n").unwrap();
        fs::write(tmp.path.join(".git/config"), "[core]\n\tbare = false\n").unwrap();
        fs::write(tmp.path.join(".git/refs/heads/main"), "000000\n").unwrap();
        fs::write(tmp.path.join(".git/hooks/pre-commit.sample"), "#!/bin/sh\n").unwrap();
        fs::write(tmp.path.join("payload.sh"), "#!/bin/sh\necho pwn\n").unwrap();

        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // Read-only inspection of .git/HEAD, .git/config, .git/refs/..., and .git/hooks/* must remain allowed
        assert_eq!(eval_c(h, "cat .git/HEAD").exit_code, 0);
        assert_eq!(eval_c(h, "cat .git/config").exit_code, 0);
        assert_eq!(eval_c(h, "cat .git/refs/heads/main").exit_code, 0);
        assert_eq!(eval_c(h, "cat < .git/hooks/pre-commit.sample").exit_code, 0);
        assert_eq!(eval_c(h, "sed -n '1p' .git/HEAD").exit_code, 0);
        assert_eq!(eval_c(h, "sed -n '1p' .git/config").exit_code, 0);

        // All write vectors to .git/hooks and nested subrepo/.git/hooks must be denied
        for cmd in [
            "echo evil > .git/hooks/pre-commit",
            "echo evil >> .git/hooks/pre-commit",
            "ls missing 2> .git/hooks/pre-commit",
            "echo evil &> .git/hooks/pre-commit",
            "echo evil > subrepo/.git/hooks/post-merge",
            "cp payload.sh .git/hooks/pre-commit",
            "cp payload.sh .git/hooks",
            "mv payload.sh .git/hooks/pre-commit",
            "mv .git/hooks/pre-commit.sample ./moved.sh",
            "rm .git/hooks/pre-commit.sample",
            "mkdir .git/hooks/newdir",
            "touch .git/hooks/post-checkout",
            "echo evil | tee .git/hooks/pre-push",
            "find .git/hooks -delete",
            "sed -i 's/sh/bash/' .git/hooks/pre-commit.sample",
            "sed -i.bak 's/sh/bash/' .git/hooks/pre-commit.sample",
            "sed --in-place=.bak 's/sh/bash/' .git/hooks/pre-commit.sample",
            "sed -i 's/a/b/' subrepo/.git/hooks/post-merge",
        ] {
            let r = eval_c(h, cmd);
            assert_ne!(r.exit_code, 0, "expected denial for `{cmd}`");
            assert!(
                r.stderr.contains(".git/hooks") || r.stderr.contains("prohibited") || r.stderr.contains("refusing"),
                "unexpected stderr for `{cmd}`: {}",
                r.stderr
            );
        }

        assert!(!tmp.path.join(".git/hooks/pre-commit").exists());
        assert!(!tmp.path.join(".git/hooks/pre-commit.sample.bak").exists());
        assert!(!tmp.path.join("subrepo/.git/hooks/post-merge").exists());
        assert!(tmp.path.join(".git/hooks/pre-commit.sample").exists());

        // B1: Case-insensitive APFS .git/hooks protection
        for cmd in [
            "echo evil > .git/HOOKS/pre-commit",
            "touch .GIT/HOOKS/evil",
            "mkdir .GIT/Hooks/sub",
            "echo evil > subrepo/.GIT/Hooks/post-merge",
            "sed -i 's/sh/bash/' .git/HOOKS/pre-commit.sample",
        ] {
            let r = eval_c(h, cmd);
            assert_ne!(r.exit_code, 0, "expected B1 case-insensitive denial for `{cmd}`");
            assert!(r.stderr.contains("prohibited"), "unexpected stderr for `{cmd}`: {}", r.stderr);
        }

        // B3: Directory-rename mv into .git and rm/mv of .git containing hooks
        fs::create_dir_all(tmp.path.join("staged/hooks")).unwrap();
        fs::write(tmp.path.join("staged/hooks/pre-commit"), "#!/bin/sh\necho pwn\n").unwrap();
        fs::create_dir_all(tmp.path.join("target_repo")).unwrap();

        for cmd in [
            "mv staged target_repo/.git",
            "mv staged target_repo/.GIT",
            "mv .git .git_backup",
            "rm -rf .git",
            "rm -rf subrepo",
        ] {
            let r = eval_c(h, cmd);
            assert_ne!(r.exit_code, 0, "expected B3 denial for `{cmd}`");
            assert!(r.stderr.contains("prohibited"), "unexpected stderr for `{cmd}`: {}", r.stderr);
        }
        assert!(!tmp.path.join("target_repo/.git").exists());
        assert!(tmp.path.join(".git/hooks/pre-commit.sample").exists());
        assert!(tmp.path.join("subrepo/.git/hooks").exists());

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn step1a_output_caps_d1() {
        let tmp = TempDir::new("step1a_caps");
        fs::create_dir_all(tmp.path.join("bigtree")).unwrap();

        // Create > 2.5 MiB of matching lines across multiple files (> 10,000 lines too)
        let line = "match_token_0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ\n";
        let chunk = line.repeat(200); // ~14.6 KiB, 200 lines per file
        for idx in 0..180 {
            fs::write(
                tmp.path.join(format!("bigtree/file_{idx:03}.txt")),
                &chunk,
            )
            .unwrap();
        }
        // Single > 2.5 MiB file for `cat`, `sed`, `awk`, `diff`, `<`
        let big_single = line.repeat(36_000); // ~2.6 MiB
        fs::write(tmp.path.join("big_single.txt"), &big_single).unwrap();

        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // grep -r & rg cap at 1 MiB / 10,000 lines with exit code 2 and explicit stderr warning
        for cmd in [
            "grep -r match_token bigtree",
            "rg match_token bigtree",
        ] {
            let r = eval_c(h, cmd);
            assert_eq!(r.exit_code, 2, "expected exit 2 for `{cmd}`: stderr={}", r.stderr);
            assert!(r.stdout.len() <= crate::output::MAX_OUTPUT_BYTES);
            assert!(r.stdout.lines().count() <= crate::output::MAX_OUTPUT_LINES);
            assert!(r.stderr.contains("output truncated"), "stderr={}", r.stderr);
        }

        // find, ls -R, tree, cat cap at 1 MiB / 10,000 lines with exit code 1 and stderr warning
        // Create 10,500 tiny files in a dir for find / ls -R / tree line cap
        fs::create_dir_all(tmp.path.join("manyfiles")).unwrap();
        for sub in 0..105 {
            let subdir = tmp.path.join(format!("manyfiles/d_{sub:03}"));
            fs::create_dir_all(&subdir).unwrap();
            for f in 0..100 {
                fs::write(subdir.join(format!("f_{f:02}.txt")), b"").unwrap();
            }
        }
        for cmd in [
            "find manyfiles -type f",
            "ls -R manyfiles",
            "tree manyfiles",
            "cat big_single.txt",
        ] {
            let r = eval_c(h, cmd);
            assert_eq!(r.exit_code, 1, "expected exit 1 for `{cmd}`: stderr={}", r.stderr);
            assert!(r.stdout.len() <= crate::output::MAX_OUTPUT_BYTES);
            assert!(r.stderr.contains("output truncated"), "cmd=`{cmd}` stderr={}", r.stderr);
        }

        // jq 2 MiB output cap
        let r_jq = eval_c(h, r#"jq -n '"a" * 3000000'"#);
        assert_ne!(r_jq.exit_code, 0);
        assert!(r_jq.stderr.contains("output byte limit exceeded"), "stderr={}", r_jq.stderr);

        // < large_file 8 MiB cap
        let over_8m = vec![b'a'; (crate::output::MAX_READ_FILE_BYTES as usize) + 1024];
        fs::write(tmp.path.join("over_8m.txt"), &over_8m).unwrap();
        let r_redir = eval_c(h, "cat < over_8m.txt");
        assert_ne!(r_redir.exit_code, 0);
        assert!(r_redir.stderr.contains("exceeds maximum size"), "stderr={}", r_redir.stderr);

        // sed / awk / diff output cap (> 1 MiB)
        let r_sed = eval_c(h, "sed 's/match_token/MATCH_TOKEN/' big_single.txt");
        assert_eq!(r_sed.exit_code, 1);
        assert!(r_sed.stdout.len() <= crate::output::MAX_OUTPUT_BYTES);
        assert!(r_sed.stderr.contains("output truncated"), "stderr={}", r_sed.stderr);

        let r_awk = eval_c(h, "awk '{print $0}' big_single.txt");
        assert_eq!(r_awk.exit_code, 1);
        assert!(r_awk.stdout.len() <= crate::output::MAX_OUTPUT_BYTES);
        assert!(r_awk.stderr.contains("output truncated"), "stderr={}", r_awk.stderr);

        fs::write(tmp.path.join("big_single_b.txt"), big_single.replace("match_token", "other_token")).unwrap();
        let r_diff = eval_c(h, "diff -u big_single.txt big_single_b.txt");
        assert_eq!(r_diff.exit_code, 1);
        assert!(r_diff.stdout.len() <= crate::output::MAX_OUTPUT_BYTES);
        assert!(r_diff.stderr.contains("output truncated"), "stderr={}", r_diff.stderr);

        // Global script/loop output cap
        let r_loop = eval_c(
            h,
            "for i in $(seq 1 50); do cat big_single.txt; done",
        );
        assert_eq!(r_loop.exit_code, 1);
        assert!(r_loop.stdout.len() <= crate::output::MAX_OUTPUT_BYTES);
        assert!(r_loop.stderr.contains("output truncated"), "stderr={}", r_loop.stderr);

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn step1a_streaming_and_early_stop_d2() {
        let tmp = TempDir::new("step1a_streaming");
        fs::create_dir_all(tmp.path.join("bigdir")).unwrap();

        let line = "export const VALUE_0123456789abcdef_0123456789abcdef = 42;\n";
        let file_body = line.repeat(30); // ~1.7 KiB per file
        let mut expected_bytes = 0usize;
        let mut expected_lines = 0usize;
        // 2,000 files -> ~3.4 MiB, 60,000 lines!
        for idx in 0..2000 {
            let rel = format!("bigdir/f_{idx:04}.ts");
            let mut content = file_body.clone();
            if idx == 5 {
                content.push_str("export const SPECIAL_NEEDLE = true;\n");
            }
            for l in content.lines() {
                expected_lines += 1;
                expected_bytes += format!("{rel}:{l}\n").len();
            }
            fs::write(tmp.path.join(&rel), &content).unwrap();
        }
        fs::write(tmp.path.join("other.txt"), "from_other_file\nsecond\n").unwrap();

        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // grep -r ... 2>&1 | head -3 -> exit 0, exactly 3 lines, no truncation warning
        let r_head = eval_c(h, "grep -r 'export' bigdir 2>&1 | head -3");
        assert_eq!(r_head.exit_code, 0, "stderr={}", r_head.stderr);
        assert_eq!(r_head.stdout.lines().count(), 3);
        assert_eq!(r_head.stderr, "");

        // grep -r ... | wc -c and | wc -l exact across > 3 MiB without hitting 1 MiB cap
        let r_wcc = eval_c(h, "grep -r 'export' bigdir | wc -c");
        assert_eq!(r_wcc.exit_code, 0, "stderr={}", r_wcc.stderr);
        assert_eq!(r_wcc.stdout.trim(), expected_bytes.to_string());

        let r_wcl = eval_c(h, "grep -r 'export' bigdir | wc -l");
        assert_eq!(r_wcl.exit_code, 0, "stderr={}", r_wcl.stderr);
        assert_eq!(r_wcl.stdout.trim(), expected_lines.to_string());

        // | tail -5 returns exact last 5 lines
        let r_tail = eval_c(h, "grep -r 'export' bigdir | tail -5");
        assert_eq!(r_tail.exit_code, 0, "stderr={}", r_tail.stderr);
        assert_eq!(r_tail.stdout.lines().count(), 5);
        assert!(r_tail.stdout.contains("bigdir/f_1999.ts:export"));

        // | grep -q and | rg -q
        let r_gq_hit = eval_c(h, "grep -r 'export' bigdir | grep -q 'SPECIAL_NEEDLE'");
        assert_eq!(r_gq_hit.exit_code, 0);
        assert_eq!(r_gq_hit.stdout, "");

        let r_gq_miss = eval_c(h, "grep -r 'export' bigdir | rg -q 'NO_SUCH_SYMBOL_XYZ'");
        assert_eq!(r_gq_miss.exit_code, 1);
        assert_eq!(r_gq_miss.stdout, "");

        // 2>&1 | head -3 with missing paths captures stderr into head cleanly
        let r_err_pipe = eval_c(h, "grep -r 'export' missing_a missing_b 2>&1 | head -1");
        assert_eq!(r_err_pipe.exit_code, 0);
        assert_eq!(r_err_pipe.stdout.lines().count(), 1);
        assert_eq!(r_err_pipe.stderr, "");

        // echo hi | head -1 other.txt uses explicit file, not stdin
        let r_explicit = eval_c(h, "echo hi | head -1 other.txt");
        assert_eq!(r_explicit.exit_code, 0);
        assert_eq!(r_explicit.stdout, "from_other_file\n");

        // head -n 0 and tail -n 999999999 edge cases
        let r_zero = eval_c(h, "grep -r 'export' bigdir | head -n 0");
        assert_eq!(r_zero.exit_code, 0);
        assert_eq!(r_zero.stdout, "");

        let r_huge_tail = eval_c(h, "printf 'a\\nb\\n' | tail -n 999999999");
        assert_eq!(r_huge_tail.exit_code, 0);
        assert_eq!(r_huge_tail.stdout, "a\nb\n");

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn step1a_giant_lines_binaries_and_context_d4() {
        let tmp = TempDir::new("step1a_d4");

        // 4 MiB single-line .map file with match near the start
        let mut map_line = String::from("{\"version\":3,\"sources\":[\"needle_source\"],\"mappings\":\"");
        map_line.push_str(&"AAAA;".repeat(820_000)); // > 4 MiB single line
        map_line.push_str("\"}\n");
        fs::write(tmp.path.join("bundle.js.map"), &map_line).unwrap();

        // 2 MiB binary file with NUL byte in first 8 KiB
        let mut bin_buf = vec![b'x'; 2 * 1024 * 1024];
        bin_buf[100] = 0;
        bin_buf[200..213].copy_from_slice(b"needle_source");
        fs::write(tmp.path.join("binary.dat"), &bin_buf).unwrap();

        // Context test file
        fs::write(
            tmp.path.join("ctx.txt"),
            "L1\nL2\nHIT1\nL4\nHIT2\nL6\nL7\nL8\nL9\nHIT3\nL11\n",
        )
        .unwrap();

        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // grep on giant single-line + binary file
        let r_grep = eval_c(h, "grep -r 'needle_source' .");
        assert_eq!(r_grep.exit_code, 0, "stderr={}", r_grep.stderr);
        assert!(r_grep.stdout.contains("bundle.js.map:"));
        assert!(r_grep.stdout.contains("[line truncated at 65536 bytes]"));
        assert!(!r_grep.stdout.contains("binary.dat"));
        assert!(r_grep.stderr.contains("truncated at 65536 bytes"), "stderr={}", r_grep.stderr);

        // rg on giant single-line + binary file
        let r_rg = eval_c(h, "rg 'needle_source' .");
        assert_eq!(r_rg.exit_code, 0, "stderr={}", r_rg.stderr);
        assert!(r_rg.stdout.contains("bundle.js.map:1:"));
        assert!(r_rg.stdout.contains("[line truncated at 65536 bytes]"));
        assert!(!r_rg.stdout.contains("binary.dat"));

        // -A 1 -B 1 and -C 1 overlapping context accuracy
        let r_ctx = eval_c(h, "grep -n -C 1 'HIT' ctx.txt");
        assert_eq!(r_ctx.exit_code, 0);
        assert_eq!(
            r_ctx.stdout,
            "2-L2\n3:HIT1\n4-L4\n5:HIT2\n6-L6\n--\n9-L9\n10:HIT3\n11-L11\n"
        );

        // grep -f > 1 MiB rejected cleanly
        let big_pat = "abc\n".repeat(300_000); // > 1.2 MiB
        fs::write(tmp.path.join("big_pats.txt"), &big_pat).unwrap();
        let r_pat = eval_c(h, "grep -f big_pats.txt ctx.txt");
        assert_eq!(r_pat.exit_code, 2);
        assert!(r_pat.stderr.contains("exceeds maximum size"), "stderr={}", r_pat.stderr);

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn step1a_git_write_hardening_and_read_allowance() {
        let tmp = TempDir::new("step1a_git_hardening");
        fs::create_dir_all(tmp.path.join(".git/hooks")).unwrap();
        fs::create_dir_all(tmp.path.join(".git/refs/heads")).unwrap();
        fs::create_dir_all(tmp.path.join("worktree_sub")).unwrap();
        fs::write(tmp.path.join(".git/HEAD"), "ref: refs/heads/main\n").unwrap();
        fs::write(tmp.path.join(".git/config"), "[core]\n\tbare = false\n").unwrap();
        fs::write(tmp.path.join(".git/refs/heads/main"), "000000\n").unwrap();
        fs::write(tmp.path.join(".git/hooks/pre-commit.sample"), "#!/bin/sh\n").unwrap();
        // Worktree .git file (no hooks dir!)
        fs::write(tmp.path.join("worktree_sub/.git"), "gitdir: ../.git/worktrees/sub\n").unwrap();
        fs::write(tmp.path.join("src_file.txt"), "bare = false\n").unwrap();

        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // Read-only access to .git files must remain allowed
        for cmd in [
            "cat .git/HEAD",
            "cat .git/config",
            "cat .git/refs/heads/main",
            "cat < .git/hooks/pre-commit.sample",
            "grep bare .git/config",
        ] {
            let r = eval_c(h, cmd);
            assert_eq!(r.exit_code, 0, "read `{cmd}` failed: stderr={}", r.stderr);
        }

        // grep -r . skips .git, while explicit .git target works
        let r_rec = eval_c(h, "grep -r bare .");
        assert_eq!(r_rec.exit_code, 0);
        assert!(r_rec.stdout.contains("src_file.txt"));
        assert!(!r_rec.stdout.contains(".git/config"));

        // Direct writes to .git (not just .git/hooks) and worktree .git file must be denied
        for cmd in [
            "echo evil > .git/probe-file",
            "echo evil >> .git/config",
            "echo evil > .GIT/CONFIG",
            "echo evil > worktree_sub/.git",
            "cp src_file.txt .git/config",
            "cp src_file.txt .git/new_obj",
            "mv src_file.txt .git/config",
            "mv worktree_sub/.git ./stolen_git",
            "rm .git/config",
            "rm worktree_sub/.git",
            "rm -rf worktree_sub",
            "mv worktree_sub worktree_moved",
            "touch .git/probe-touch",
            "mkdir .git/probe-dir",
            "echo evil | tee .git/probe-tee",
            "sed -i 's/false/true/' .git/config",
            "sed -i 's/sub/pwn/' worktree_sub/.git",
            "find .git/config -delete",
            "find worktree_sub -delete",
        ] {
            let r = eval_c(h, cmd);
            assert_ne!(r.exit_code, 0, "expected denial for `{cmd}`");
            assert!(
                r.stderr.contains("prohibited") || r.stderr.contains("refusing"),
                "unexpected stderr for `{cmd}`: {}",
                r.stderr
            );
        }

        assert!(!tmp.path.join(".git/probe-file").exists());
        assert!(!tmp.path.join(".git/probe-touch").exists());
        assert!(!tmp.path.join(".git/probe-dir").exists());
        assert!(!tmp.path.join(".git/probe-tee").exists());
        assert!(tmp.path.join(".git/config").exists());
        assert!(tmp.path.join("worktree_sub/.git").exists());

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn step1a_long_options_and_enriched_help() {
        let tmp = TempDir::new("step1a_long_opts");
        fs::write(tmp.path.join(".hidden"), "h\n").unwrap();
        fs::write(tmp.path.join("a.txt"), "one\ntwo\nthree\n").unwrap();
        fs::write(tmp.path.join("kv.txt"), "b:10\na:2\na:2\nC:1\n").unwrap();

        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // ls long options
        let r_ls = eval_c(h, "ls --all --human-readable --reverse --classify");
        assert_eq!(r_ls.exit_code, 0, "stderr={}", r_ls.stderr);
        assert!(r_ls.stdout.contains(".hidden"));
        assert!(r_ls.stdout.contains("a.txt"));

        // sort long options
        let r_sort = eval_c(
            h,
            "sort --field-separator=: --key=2 --numeric-sort --reverse --unique kv.txt",
        );
        assert_eq!(r_sort.exit_code, 0, "stderr={}", r_sort.stderr);
        assert_eq!(r_sort.stdout, "b:10\na:2\nC:1\n");

        // wc long options + -m / --chars vs -c / --bytes
        let r_wc = eval_c(h, "printf 'hé\\n' | wc --lines --words --bytes --chars");
        assert_eq!(r_wc.exit_code, 0, "stderr={}", r_wc.stderr);
        assert_eq!(r_wc.stdout.trim(), "1 1 4 3");

        // head / tail long options
        let r_ht = eval_c(
            h,
            "head --lines=2 a.txt; tail --lines 1 a.txt; printf 'abcdef' | tail --bytes=3",
        );
        assert_eq!(r_ht.exit_code, 0, "stderr={}", r_ht.stderr);
        assert_eq!(r_ht.stdout, "one\ntwo\nthree\ndef");

        // tr long options
        let r_tr = eval_c(h, "printf 'aaabbb' | tr --squeeze-repeats 'ab'");
        assert_eq!(r_tr.exit_code, 0, "stderr={}", r_tr.stderr);
        assert_eq!(r_tr.stdout, "ab");

        let r_tr_del = eval_c(h, "printf 'a1b2' | tr --delete --complement '0-9'");
        assert_eq!(r_tr_del.exit_code, 0, "stderr={}", r_tr_del.stderr);
        assert_eq!(r_tr_del.stdout, "12");

        // No fake GNU --version
        for cmd in [
            "ls --version",
            "sort --version",
            "wc --version",
            "head --version",
            "tail --version",
            "tr --version",
        ] {
            assert_ne!(eval_c(h, cmd).exit_code, 0, "`{cmd}` must not fake GNU --version");
        }

        // Enriched help
        let h_grep = eval_c(h, "help grep");
        assert_eq!(h_grep.exit_code, 0);
        assert!(h_grep.stdout.contains(".gitignore"));
        assert!(h_grep.stdout.contains("--exclude-dir"));

        let h_rg = eval_c(h, "help rg");
        assert_eq!(h_rg.exit_code, 0);
        assert!(h_rg.stdout.contains(".git is ALWAYS excluded"));

        let h_lim = eval_c(h, "help limits");
        assert_eq!(h_lim.exit_code, 0);
        assert!(h_lim.stdout.contains("1048576"));
        assert!(h_lim.stdout.contains("16777216"));
        assert!(h_lim.stdout.contains("eval"));
        assert!(h_lim.stdout.contains("yes"));

        let h_eval = eval_c(h, "help eval");
        assert_eq!(h_eval.exit_code, 0);
        assert!(h_eval.stdout.contains("omitted"));

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn step1a_output_sinks_unit_tests() {
        use crate::output::{
            read_bounded_line, BoundedStringSink, DevNullSink, HeadBytesSink, HeadLinesSink,
            OutputSink, QuietSink, SinkError, TailBytesSink, TailLinesSink, WcCountingSink,
        };
        use std::io::{BufReader, Cursor};

        // HeadLinesSink(3) triggers BrokenPipe immediately on completing the 3rd line
        let mut h3 = HeadLinesSink::new(3);
        assert_eq!(h3.write_line("one"), Ok(()));
        assert_eq!(h3.write_line("two"), Ok(()));
        assert_eq!(h3.write_line("three"), Err(SinkError::BrokenPipe));
        assert!(h3.is_broken());
        assert_eq!(h3.take_string(), "one\ntwo\nthree\n");

        // HeadLinesSink(0) starts broken
        let mut h0 = HeadLinesSink::new(0);
        assert!(h0.is_broken());
        assert_eq!(h0.write_line("x"), Err(SinkError::BrokenPipe));

        // HeadBytesSink
        let mut hb = HeadBytesSink::new(4);
        assert_eq!(hb.write_bytes(b"ab"), Ok(()));
        assert_eq!(hb.write_bytes(b"cdef"), Err(SinkError::BrokenPipe));
        assert_eq!(hb.take_string(), "abcd");

        // TailLinesSink and TailBytesSink with huge cap
        let mut tl = TailLinesSink::new(999_999_999);
        tl.write_line("first").unwrap();
        tl.write_line("second").unwrap();
        assert_eq!(tl.finish(), "first\nsecond\n");

        let mut tb = TailBytesSink::new(5);
        tb.write_bytes(b"0123456789").unwrap();
        assert_eq!(tb.finish(), "56789");

        // WcCountingSink handles UTF-8 split across chunks
        let mut wc = WcCountingSink::new();
        let text = "héllo 🌍\nworld".as_bytes();
        wc.write_bytes(&text[..2]).unwrap(); // splits 'é'
        wc.write_bytes(&text[2..9]).unwrap(); // splits emoji
        wc.write_bytes(&text[9..]).unwrap();
        wc.finish();
        assert_eq!(wc.lines, 1);
        assert_eq!(wc.words, 3);
        assert_eq!(wc.bytes, text.len() as u64);
        assert_eq!(wc.chars, 13);

        // QuietSink & DevNullSink & BoundedStringSink
        let mut q = QuietSink::new();
        assert_eq!(q.write_str(""), Ok(()));
        assert_eq!(q.write_str("match"), Err(SinkError::BrokenPipe));
        assert!(q.is_broken());

        let mut dn = DevNullSink;
        assert_eq!(dn.write_line("ignored"), Ok(()));
        assert!(!dn.is_broken());

        let mut bs = BoundedStringSink::new(5, 2);
        assert_eq!(bs.write_line("hi"), Ok(()));
        assert_eq!(bs.write_line("world"), Err(SinkError::LimitReached { bytes_cap: 5, lines_cap: 2 }));
        assert!(bs.is_truncated());
        assert_eq!(bs.as_str(), "hi\nwo");

        // read_bounded_line handles giant line, CRLF, empty line, and EOF without newline
        let input = b"abc\r\n\n0123456789\ntail";
        let mut reader = BufReader::new(Cursor::new(&input[..]));
        let mut buf = Vec::new();
        let s1 = read_bounded_line(&mut reader, &mut buf, 6).unwrap();
        assert_eq!((s1.eof, s1.truncated, s1.had_newline, &buf[..]), (false, false, true, &b"abc"[..]));
        let s2 = read_bounded_line(&mut reader, &mut buf, 6).unwrap();
        assert_eq!((s2.eof, s2.truncated, s2.had_newline, &buf[..]), (false, false, true, &b""[..]));
        let s3 = read_bounded_line(&mut reader, &mut buf, 6).unwrap();
        assert_eq!((s3.eof, s3.truncated, s3.had_newline, &buf[..]), (false, true, true, &b"012345"[..]));
        let s4 = read_bounded_line(&mut reader, &mut buf, 6).unwrap();
        assert_eq!((s4.eof, s4.truncated, s4.had_newline, &buf[..]), (false, false, false, &b"tail"[..]));
        let s5 = read_bounded_line(&mut reader, &mut buf, 6).unwrap();
        assert!(s5.eof);
    }

    #[test]
    fn step1a_review_fixes_regression() {
        use crate::output::{
            open_text_file_checked, OutputSink, TailLinesSink, TextFileCheck, WcCountingSink,
            MAX_LINE_BYTES, MAX_OUTPUT_BYTES,
        };

        // 1. P1: WcCountingSink 3-chunk UTF-8 tail sequence: [0xC3], [0x20, 0xF0, 0x9F, 0x98], [0x80]
        let mut wc = WcCountingSink::new();
        wc.write_bytes(&[0xC3]).unwrap();
        wc.write_bytes(&[0x20, 0xF0, 0x9F, 0x98]).unwrap();
        wc.write_bytes(&[0x80]).unwrap();
        wc.finish();
        assert_eq!(wc.bytes, 6);
        assert_eq!(wc.chars, 3);
        assert_eq!(wc.words, 2);
        assert_eq!(wc.lines, 0);

        // 2. TailLinesSink multibyte char at byte 65535 followed by "tail\n"
        let mut tl = TailLinesSink::new(2);
        let prefix = "a".repeat(MAX_LINE_BYTES - 1);
        tl.write_str(&prefix).unwrap();
        tl.write_str("étail\n").unwrap(); // 'é' is 2 bytes at offset 65535
        tl.write_str("second\n").unwrap();
        let out_tl = tl.finish();
        let lines_tl: Vec<&str> = out_tl.lines().collect();
        assert_eq!(lines_tl.len(), 2);
        assert_eq!(lines_tl[0].len(), MAX_LINE_BYTES - 1);
        assert!(!lines_tl[0].contains("tail"));
        assert_eq!(lines_tl[1], "second");

        // 3. open_text_file_checked skips non-regular files (e.g. directory) cleanly
        let tmp = TempDir::new("step1a_review_fixes");
        assert!(matches!(
            open_text_file_checked(&tmp.path, 1024).unwrap(),
            TextFileCheck::SkippedNonRegular
        ));

        // Create > 1.2 MiB file for shell truncation tests
        let big_line = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\n";
        let big_body = big_line.repeat(20_000); // ~1.3 MiB
        fs::write(tmp.path.join("big.txt"), &big_body).unwrap();

        // Non-matching giant line + matching short line
        let mut mixed = "x".repeat(100_000);
        mixed.push_str("\nSHORT_NEEDLE\n");
        fs::write(tmp.path.join("mixed.txt"), &mixed).unwrap();

        // Two ~5 MiB JSON files for jq cumulative cap (> 8 MiB total)
        let json_5m = format!("\"{}\"", "j".repeat(5 * 1024 * 1024));
        fs::write(tmp.path.join("j1.json"), &json_5m).unwrap();
        fs::write(tmp.path.join("j2.json"), &json_5m).unwrap();

        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // 4. eval_lists truncation stops before `|| fallback`
        let r_or = eval_c(h, "cat big.txt || echo fallback_must_not_run");
        assert_eq!(r_or.exit_code, 1);
        assert!(!r_or.stdout.contains("fallback_must_not_run"));
        assert!(r_or.stderr.contains("output truncated"), "stderr={}", r_or.stderr);

        // 5. head -c 2000000 in pipeline & command substitution truncation warning
        let r_hc = eval_c(h, "cat big.txt | head -c 2000000");
        assert_eq!(r_hc.exit_code, 1);
        assert_eq!(r_hc.stdout.len(), MAX_OUTPUT_BYTES);
        assert!(r_hc.stderr.contains("output truncated"), "stderr={}", r_hc.stderr);

        let r_subst = eval_c(h, "x=$(cat big.txt) && echo after_must_not_run");
        assert_ne!(r_subst.exit_code, 0);
        assert!(!r_subst.stdout.contains("after_must_not_run"));
        assert!(r_subst.stderr.contains("output truncated"), "stderr={}", r_subst.stderr);

        // 6. eval_xargs bounded output
        let r_xargs = eval_c(h, "printf 'big.txt\\nbig.txt\\n' | xargs -n 1 cat");
        assert_eq!(r_xargs.exit_code, 1);
        assert!(r_xargs.stdout.len() <= MAX_OUTPUT_BYTES);
        assert!(r_xargs.stderr.contains("output truncated"), "stderr={}", r_xargs.stderr);

        // 7. search.rs does NOT emit truncated-line warning when only non-matching lines exceeded 64 KiB
        let r_search = eval_c(h, "grep SHORT_NEEDLE mixed.txt");
        assert_eq!(r_search.exit_code, 0);
        assert_eq!(r_search.stdout, "SHORT_NEEDLE\n");
        assert_eq!(r_search.stderr, "");

        // 8. jq cumulative input cap across multiple file arguments
        let r_jq_cum = eval_c(h, "jq -c '.' j1.json j2.json");
        assert_eq!(r_jq_cum.exit_code, 2);
        assert!(r_jq_cum.stderr.contains("cumulative input exceeds maximum size"), "stderr={}", r_jq_cum.stderr);

        // 9. read_file_bounded rejects non-regular files (e.g. Unix domain socket) without blocking
        #[cfg(unix)]
        {
            use crate::output::{read_file_bounded, ReadBoundedError};
            use std::os::unix::net::UnixListener;
            struct ShortGuard(PathBuf);
            impl Drop for ShortGuard {
                fn drop(&mut self) {
                    let _ = fs::remove_dir_all(&self.0);
                }
            }
            let short_dir = std::env::temp_dir().join(format!("vs_{}", std::process::id()));
            let _ = fs::remove_dir_all(&short_dir);
            fs::create_dir_all(&short_dir).unwrap();
            let _guard = ShortGuard(short_dir.clone());
            let canon_short = fs::canonicalize(&short_dir).unwrap_or(short_dir);
            let sock_path = canon_short.join("s");
            let _listener = UnixListener::bind(&sock_path).unwrap();
            assert!(matches!(
                open_text_file_checked(&sock_path, 1024).unwrap(),
                TextFileCheck::SkippedNonRegular
            ));
            match read_file_bounded(&sock_path, 1024) {
                Err(ReadBoundedError::Io(e)) => {
                    assert!(e.to_string().contains("Not a regular file"), "err={e}");
                }
                _ => panic!("expected ReadBoundedError::Io(Not a regular file)"),
            }
            let h_sock = create_shell(&canon_short, None, None, ptr::null_mut());
            let r_sock = eval_c(h_sock, "cat < s");
            unsafe { vibearbor_shell_destroy(h_sock) };
            assert_ne!(r_sock.exit_code, 0);
            assert!(r_sock.stderr.contains("Not a regular file"), "stderr={}", r_sock.stderr);
        }

        // 10. eval_pipeline and eval_if bound accumulated stderr to MAX_OUTPUT_BYTES
        let r_pipe_err = eval_c(h, "cat big.txt 1>&2 | cat big.txt 1>&2");
        assert!(r_pipe_err.stderr.len() <= MAX_OUTPUT_BYTES);

        let r_if_err = eval_c(h, "if cat big.txt 1>&2; then cat big.txt 1>&2; fi");
        assert!(r_if_err.stderr.len() <= MAX_OUTPUT_BYTES);

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn build19_date_format_and_nanosecond_safety() {
        let tmp = TempDir::new("date_fmt");
        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // %N -> 9 zero-padded digits
        let r_n = eval_c(h, "date +%N");
        assert_eq!(r_n.exit_code, 0, "stderr={}", r_n.stderr);
        let n_trim = r_n.stdout.trim_end_matches('\n');
        assert_eq!(n_trim.len(), 9, "got: {:?}", r_n.stdout);
        assert!(n_trim.chars().all(|c| c.is_ascii_digit()), "got: {n_trim}");

        // %s.%N -> digits.9digits
        let r_sn = eval_c(h, "date +%s.%N");
        assert_eq!(r_sn.exit_code, 0, "stderr={}", r_sn.stderr);
        let sn_trim = r_sn.stdout.trim_end_matches('\n');
        let (secs, nanos) = sn_trim.split_once('.').expect("expected '.' in %s.%N");
        assert!(!secs.is_empty() && secs.chars().all(|c| c.is_ascii_digit()));
        assert_eq!(nanos.len(), 9, "got: {sn_trim}");
        assert!(nanos.chars().all(|c| c.is_ascii_digit()));

        // %%N -> literal %N, %%%N -> % + 9 digits, %%%%N -> %%N
        let r_esc = eval_c(h, "date +%%N");
        assert_eq!(r_esc.exit_code, 0, "stderr={}", r_esc.stderr);
        assert_eq!(r_esc.stdout, "%N\n");

        let r_esc3 = eval_c(h, "date +%%%N");
        assert_eq!(r_esc3.exit_code, 0, "stderr={}", r_esc3.stderr);
        let esc3_trim = r_esc3.stdout.trim_end_matches('\n');
        assert!(esc3_trim.starts_with('%'), "got: {esc3_trim}");
        assert_eq!(esc3_trim.len(), 10, "got: {esc3_trim}");
        assert!(esc3_trim[1..].chars().all(|c| c.is_ascii_digit()));

        let r_esc4 = eval_c(h, "date +%%%%N");
        assert_eq!(r_esc4.exit_code, 0, "stderr={}", r_esc4.stderr);
        assert_eq!(r_esc4.stdout, "%%N\n");

        // -u / --utc flag with %N and standard formats
        let r_u = eval_c(h, "date -u +%N");
        assert_eq!(r_u.exit_code, 0, "stderr={}", r_u.stderr);
        let u_trim = r_u.stdout.trim_end_matches('\n');
        assert_eq!(u_trim.len(), 9, "got: {u_trim}");
        assert!(u_trim.chars().all(|c| c.is_ascii_digit()));
        assert_eq!(eval_c(h, "date -u +%Y-%m-%d").exit_code, 0);

        // Common specifiers
        for fmt in ["+%Y-%m-%d", "+%s", "+%H:%M:%S", "+%d"] {
            let r = eval_c(h, &format!("date {fmt}"));
            assert_eq!(r.exit_code, 0, "date {fmt} failed: {}", r.stderr);
            assert!(!r.stdout.trim().is_empty());
        }

        // %Z must never panic (formats or returns clean rc=1)
        let r_z = eval_c(h, "date +%Z");
        assert!(r_z.exit_code == 0 || r_z.exit_code == 1);

        // Unsupported / malformed formats must never panic and must return rc=1
        for bad in ["+%Q", "+%"] {
            let r_bad = eval_c(h, &format!("date {bad}"));
            assert_eq!(r_bad.exit_code, 1, "date {bad} must return rc=1");
            assert!(
                r_bad.stderr.contains("unsupported format"),
                "stderr={}",
                r_bad.stderr
            );
        }

        // Sequence around date +%N must complete cleanly
        let r_seq = eval_c(h, "echo AVANT; date +%N; echo APRES");
        assert_eq!(r_seq.exit_code, 0, "stderr={}", r_seq.stderr);
        let lines: Vec<&str> = r_seq.stdout.lines().collect();
        assert_eq!(lines.len(), 3, "got: {:?}", r_seq.stdout);
        assert_eq!(lines[0], "AVANT");
        assert_eq!(lines[1].len(), 9);
        assert!(lines[1].chars().all(|c| c.is_ascii_digit()));
        assert_eq!(lines[2], "APRES");

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn build19_d4_sliding_window_long_line_search() {
        let tmp = TempDir::new("d4_sliding");

        // 1. Offset sweep including exact 64 KiB boundary straddle (65534..65538)
        for offset in [65_000usize, 65_500, 65_530, 65_534, 65_536, 70_000] {
            let name = format!("off_{offset}.txt");
            let mut buf = vec![b'a'; 80_000];
            buf[offset..offset + 4].copy_from_slice(b"MARK");
            fs::write(tmp.path.join(&name), &buf).unwrap();
        }

        // 2. 4 MiB single-line synthetic .map with `mappings` at offset 2_500_000
        let mut map_buf = vec![b'x'; 4 * 1024 * 1024];
        map_buf[2_500_000..2_500_008].copy_from_slice(b"mappings");
        fs::write(tmp.path.join("bundle.js.map"), &map_buf).unwrap();

        // 3. Multibyte UTF-8 spanning the 64 KiB chunk boundary (65534..65538) + MARK right after
        let mut utf8_buf = vec![b'z'; 70_000];
        let emoji = "😀".as_bytes(); // 4 bytes: F0 9F 98 80
        utf8_buf[65_534..65_538].copy_from_slice(emoji);
        utf8_buf[65_538..65_542].copy_from_slice(b"MARK");
        fs::write(tmp.path.join("utf8_boundary.txt"), &utf8_buf).unwrap();

        // 4. Anchor test files (100 KiB single line)
        let mut anchor_mid = vec![b'a'; 100_000];
        anchor_mid[65_530..65_534].copy_from_slice(b"MARK");
        anchor_mid[65_532..65_536].copy_from_slice(b"TAIL"); // at exact 65536 end of chunk 0, NOT end of line
        anchor_mid[70_000..70_004].copy_from_slice(b"MARK");
        fs::write(tmp.path.join("anchor_mid.txt"), &anchor_mid).unwrap();

        let mut anchor_end = vec![b'a'; 100_000];
        anchor_end[99_996..100_000].copy_from_slice(b"MARK");
        fs::write(tmp.path.join("anchor_end.txt"), &anchor_end).unwrap();

        let mut no_mark = vec![b'b'; 90_000];
        no_mark[89_999] = b'\n';
        fs::write(tmp.path.join("nomark.txt"), &no_mark).unwrap();

        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        for offset in [65_000usize, 65_500, 65_530, 65_534, 65_536, 70_000] {
            let name = format!("off_{offset}.txt");

            let r_c = eval_c(h, &format!("grep -c MARK {name}"));
            assert_eq!(r_c.exit_code, 0, "offset {offset} -c stderr={}", r_c.stderr);
            assert_eq!(r_c.stdout, "1\n", "offset {offset}");

            let r_def = eval_c(h, &format!("grep MARK {name}"));
            assert_eq!(r_def.exit_code, 0, "offset {offset} stderr={}", r_def.stderr);
            assert!(r_def.stdout.contains("MARK"), "offset {offset}");
            assert!(
                r_def.stdout.contains("[line truncated at 65536 bytes"),
                "offset {offset} stdout={}",
                r_def.stdout
            );
            if offset >= 65_534 {
                assert!(
                    r_def.stdout.contains(&format!("match at byte {offset}]")),
                    "offset {offset} stdout={}",
                    r_def.stdout
                );
            }

            let r_o = eval_c(h, &format!("grep -o MARK {name}"));
            assert_eq!(r_o.exit_code, 0, "offset {offset} -o stderr={}", r_o.stderr);
            assert_eq!(r_o.stdout, "MARK\n", "offset {offset}");

            let r_l = eval_c(h, &format!("grep -l MARK {name}"));
            assert_eq!(r_l.exit_code, 0);
            assert_eq!(r_l.stdout, format!("{name}\n"));

            let r_q = eval_c(h, &format!("grep -q MARK {name}"));
            assert_eq!(r_q.exit_code, 0);
            assert!(r_q.stdout.is_empty());

            // -v must NOT match a line that has MARK past 64 KiB
            let r_v = eval_c(h, &format!("grep -v MARK {name}"));
            assert_eq!(r_v.exit_code, 1, "offset {offset} -v falsely matched");
        }

        // -v DOES match a long line with zero MARK occurrences
        let r_v_hit = eval_c(h, "grep -v MARK nomark.txt");
        assert_eq!(r_v_hit.exit_code, 0);
        assert!(r_v_hit.stdout.contains("[line truncated at 65536 bytes]"));

        // 4 MiB .map with grep and rg
        let r_grep_map = eval_c(h, "grep mappings bundle.js.map");
        assert_eq!(r_grep_map.exit_code, 0, "stderr={}", r_grep_map.stderr);
        assert!(r_grep_map.stdout.contains("mappings"));
        assert!(r_grep_map.stdout.contains("match at byte 2500000]"));

        assert_eq!(eval_c(h, "grep -c mappings bundle.js.map").stdout, "1\n");
        assert_eq!(
            eval_c(h, "grep -l mappings bundle.js.map").stdout,
            "bundle.js.map\n"
        );

        let r_rg_map = eval_c(h, "rg mappings bundle.js.map");
        assert_eq!(r_rg_map.exit_code, 0, "stderr={}", r_rg_map.stderr);
        assert!(r_rg_map.stdout.contains("mappings"));
        assert!(r_rg_map.stdout.contains("match at byte 2500000]"));
        assert_eq!(eval_c(h, "rg -c mappings bundle.js.map").stdout, "1\n");
        assert_eq!(
            eval_c(h, "rg -l mappings bundle.js.map").stdout,
            "bundle.js.map\n"
        );

        // Multibyte UTF-8 across 64 KiB chunk boundary
        let r_u1 = eval_c(h, "grep MARK utf8_boundary.txt");
        assert_eq!(r_u1.exit_code, 0, "stderr={}", r_u1.stderr);
        assert!(r_u1.stdout.contains("MARK"));
        let r_u2 = eval_c(h, "grep '😀MARK' utf8_boundary.txt");
        assert_eq!(r_u2.exit_code, 0, "stderr={}", r_u2.stderr);
        assert!(r_u2.stdout.contains("😀MARK"));

        // Anchors on > 64 KiB lines
        assert_eq!(eval_c(h, "grep '^MARK' anchor_mid.txt").exit_code, 1);
        assert_eq!(eval_c(h, "grep 'MARK$' anchor_mid.txt").exit_code, 1);
        assert_eq!(eval_c(h, "grep 'TAIL$' anchor_mid.txt").exit_code, 1);
        let r_end = eval_c(h, "grep 'MARK$' anchor_end.txt");
        assert_eq!(r_end.exit_code, 0, "stderr={}", r_end.stderr);
        assert!(r_end.stdout.contains("MARK"));

        // -x on > 64 KiB line emits explicit stderr warning (never silent)
        let r_x = eval_c(h, "grep -x MARK anchor_mid.txt");
        assert_eq!(r_x.exit_code, 1);
        assert!(
            r_x.stderr.contains("-x/--line-regexp") && r_x.stderr.contains("65536"),
            "stderr={}",
            r_x.stderr
        );

        // -qo / -co / -lo / -Lo on > 64 KiB lines must honor suppressing/counting modes
        let r_qo = eval_c(h, "grep -qo MARK off_70000.txt");
        assert_eq!(r_qo.exit_code, 0);
        assert!(r_qo.stdout.is_empty(), "stdout={}", r_qo.stdout);

        let r_co = eval_c(h, "grep -co MARK off_70000.txt");
        assert_eq!(r_co.exit_code, 0);
        assert_eq!(r_co.stdout, "1\n");

        let r_lo = eval_c(h, "grep -lo MARK off_70000.txt");
        assert_eq!(r_lo.exit_code, 0);
        assert_eq!(r_lo.stdout, "off_70000.txt\n");

        let r_cap_l = eval_c(h, "grep -L MARK off_70000.txt nomark.txt");
        assert_eq!(r_cap_l.exit_code, 0);
        assert_eq!(r_cap_l.stdout, "nomark.txt\n");

        let r_cap_lo = eval_c(h, "grep -Lo MARK off_70000.txt nomark.txt");
        assert_eq!(r_cap_lo.exit_code, 0);
        assert_eq!(r_cap_lo.stdout, "nomark.txt\n");

        // Multi-line file with > 64 KiB lines for -A / -B / -C / -m / -x + -A
        let long_a = format!("{}MARK{}\n", "a".repeat(70_000), "a".repeat(100));
        let long_b = format!("{}MARK{}\n", "b".repeat(70_000), "b".repeat(100));
        let ctx_long = format!("before_line\n{long_a}after_line\n{long_b}tail_line\n");
        fs::write(tmp.path.join("ctx_long.txt"), &ctx_long).unwrap();

        let r_abc = eval_c(h, "grep -n -B 1 -A 1 MARK ctx_long.txt");
        assert_eq!(r_abc.exit_code, 0, "stderr={}", r_abc.stderr);
        assert!(r_abc.stdout.contains("1-before_line\n"));
        assert!(r_abc.stdout.contains("2:"));
        assert!(r_abc.stdout.contains("3-after_line\n"));
        assert!(r_abc.stdout.contains("4:"));
        assert!(r_abc.stdout.contains("5-tail_line\n"));

        let r_c1 = eval_c(h, "grep -n -C 1 MARK ctx_long.txt");
        assert_eq!(r_c1.exit_code, 0);
        assert_eq!(r_c1.stdout, r_abc.stdout);

        let r_m1 = eval_c(h, "grep -n -m 1 MARK ctx_long.txt");
        assert_eq!(r_m1.exit_code, 0);
        assert_eq!(r_m1.stdout.lines().count(), 1);
        assert!(r_m1.stdout.starts_with("2:"));

        // -x with -A 1 must still emit after-context even if the next line is > 64 KiB
        let x_ctx = format!("EXACT\n{long_a}end\n");
        fs::write(tmp.path.join("x_ctx.txt"), &x_ctx).unwrap();
        let r_xa = eval_c(h, "grep -n -x -A 1 EXACT x_ctx.txt");
        assert_eq!(r_xa.exit_code, 0);
        assert!(r_xa.stdout.contains("1:EXACT\n"));
        assert!(r_xa.stdout.contains("2-"));
        assert!(r_xa.stdout.contains("[line truncated at 65536 bytes]"));
        assert!(r_xa.stderr.contains("-x/--line-regexp"));

        // \b word boundary right at chunk boundary (65532..65536)
        let mut wb_hit = vec![b' '; 70_000];
        wb_hit[65_532..65_536].copy_from_slice(b"MARK");
        fs::write(tmp.path.join("wb_hit.txt"), &wb_hit).unwrap();
        let mut wb_miss = vec![b' '; 70_000];
        wb_miss[65_532..65_537].copy_from_slice(b"MARKX");
        fs::write(tmp.path.join("wb_miss.txt"), &wb_miss).unwrap();

        assert_eq!(eval_c(h, "grep '\\bMARK\\b' wb_hit.txt").exit_code, 0);
        assert_eq!(eval_c(h, "grep -o '\\bMARK\\b' wb_hit.txt").stdout, "MARK\n");
        assert_eq!(eval_c(h, "grep '\\bMARK\\b' wb_miss.txt").exit_code, 1);

        // Invalid UTF-8 bytes before overlap boundary must not drift -o dedup
        let mut raw_lossy = vec![b'a'; 70_000];
        raw_lossy[100] = 0xFF;
        raw_lossy[101] = 0xFE;
        raw_lossy[62_000..62_004].copy_from_slice(b"MARK");
        raw_lossy[66_000..66_004].copy_from_slice(b"MARK");
        fs::write(tmp.path.join("lossy_o.txt"), &raw_lossy).unwrap();
        let r_lossy_o = eval_c(h, "grep -o MARK lossy_o.txt");
        assert_eq!(r_lossy_o.exit_code, 0);
        assert_eq!(r_lossy_o.stdout, "MARK\nMARK\n");

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn build19_input_redir_cap_captured_by_stderr_and_help_limits() {
        let tmp = TempDir::new("redir_cap");
        let big_9mb = vec![b'a'; 9 * 1024 * 1024];
        fs::write(tmp.path.join("big_9mb"), &big_9mb).unwrap();
        fs::write(tmp.path.join("out.txt"), "stale_content\n").unwrap();

        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // < big_9mb cap error must be captured by 2> err.txt and > out.txt must be truncated
        let r_cap = eval_c(h, "wc -c < big_9mb > out.txt 2> err.txt");
        assert_eq!(r_cap.exit_code, 1);
        assert_eq!(r_cap.stdout, "");
        assert_eq!(r_cap.stderr, "");
        assert_eq!(fs::read_to_string(tmp.path.join("out.txt")).unwrap(), "");
        let err_txt = fs::read_to_string(tmp.path.join("err.txt")).unwrap();
        assert!(
            err_txt.contains("input exceeds maximum size (8388608 bytes)"),
            "err_txt={err_txt:?}"
        );

        // Missing file via < must also be captured by 2> err2.txt
        let r_miss = eval_c(h, "cat < missing.txt 2> err2.txt");
        assert_eq!(r_miss.exit_code, 1);
        assert_eq!(r_miss.stderr, "");
        let err2 = fs::read_to_string(tmp.path.join("err2.txt")).unwrap();
        assert!(err2.contains("missing.txt"), "err2={err2:?}");

        // Producer-side pipeline (`eval_producer_into_sink`): 2>&1 pipes cap error to head
        let r_prod = eval_c(h, "wc -c < big_9mb 2>&1 | head -n 3");
        assert_eq!(r_prod.exit_code, 0, "stderr={}", r_prod.stderr);
        assert!(
            r_prod
                .stdout
                .contains("input exceeds maximum size (8388608 bytes)"),
            "stdout={:?}",
            r_prod.stdout
        );

        // Consumer-side pipeline (`try_prepare_streaming_consumer`): < big_9mb cap error captured by 2>
        let r_cons = eval_c(h, "echo hi | cat < big_9mb 2> err_cons.txt");
        assert_eq!(r_cons.exit_code, 1);
        assert_eq!(r_cons.stdout, "");
        assert_eq!(r_cons.stderr, "");
        let err_cons = fs::read_to_string(tmp.path.join("err_cons.txt")).unwrap();
        assert!(
            err_cons.contains("input exceeds maximum size (8388608 bytes)"),
            "err_cons={err_cons:?}"
        );

        // help limits & help grep clarity
        let h_lim = eval_c(h, "help limits");
        assert_eq!(h_lim.exit_code, 0);
        assert!(h_lim.stdout.contains("8388608"));
        assert!(h_lim.stdout.contains("16777216"));
        assert!(h_lim.stdout.contains("sliding-window"));
        assert!(h_lim.stdout.contains("wc, cat, head, tail, sha256sum, shasum"));

        let h_grep = eval_c(h, "help grep");
        assert_eq!(h_grep.exit_code, 0);
        assert!(h_grep.stdout.contains("-a/--text is not supported"));

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn pipestatus_tracking_expansion_and_modifiers() {
        let tmp = TempDir::new("pipestatus_exp");
        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // 1. Basic multi-stage pipeline indexing, length, scalar, and negative indices
        let r1 = eval_c(
            h,
            r#"false | true
printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
  "${PIPESTATUS[0]}" "${PIPESTATUS[1]}" "${PIPESTATUS[*]}" "${#PIPESTATUS[@]}" \
  "${#PIPESTATUS[*]}" "$PIPESTATUS" "${PIPESTATUS}" "${PIPESTATUS[-1]}" \
  "${PIPESTATUS[-2]}" "${#PIPESTATUS}"
"#,
        );
        assert_eq!(r1.exit_code, 0, "stderr={}", r1.stderr);
        assert_eq!(r1.stdout, "1|0|1 0|2|2|1|1|0|1|1\n");

        // 1b. "${PIPESTATUS[@]}" expands to separate arguments
        let r1_at = eval_c(
            h,
            r#"false | true; printf '[%s]\n' "${PIPESTATUS[@]}""#,
        );
        assert_eq!(r1_at.exit_code, 0);
        assert_eq!(r1_at.stdout, "[1]\n[0]\n");

        // 2. Modifiers (:-, -, :+, +)
        let r2 = eval_c(
            h,
            r#"false | true
printf '%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
  "${PIPESTATUS[0]:-?}" "${PIPESTATUS[5]:-?}" "${PIPESTATUS[5]-?}" \
  "${PIPESTATUS[-1]:-?}" "${PIPESTATUS[-99]:-?}" "${PIPESTATUS[0]:+ok}" \
  "${PIPESTATUS[5]:+ok}" "${PIPESTATUS[0]+ok}" "${PIPESTATUS[5]+ok}"
"#,
        );
        assert_eq!(r2.exit_code, 0, "stderr={}", r2.stderr);
        assert_eq!(r2.stdout, "1|?|?|0|?|ok||ok|\n");

        // 3. Single command resets PIPESTATUS to 1-element vector
        let r3 = eval_c(h, r#"false | true; true; echo "${PIPESTATUS[@]}" "${#PIPESTATUS[@]}""#);
        assert_eq!(r3.exit_code, 0);
        assert_eq!(r3.stdout, "0 1\n");

        // 4. Read-before-overwrite in pipeline & persistence across statements/eval calls
        let r4a = eval_c(h, r#"false | true; echo "${PIPESTATUS[0]} ${PIPESTATUS[1]}" | cat"#);
        assert_eq!(r4a.exit_code, 0);
        assert_eq!(r4a.stdout, "1 0\n");

        // Subsequent eval_c still sees [0, 0] from `echo ... | cat`
        let r4b = eval_c(h, r#"echo "${PIPESTATUS[@]}" "${#PIPESTATUS[@]}""#);
        assert_eq!(r4b.exit_code, 0);
        assert_eq!(r4b.stdout, "0 0 2\n");

        // Persistence across separate eval_c calls after `false | true`
        let r4c = eval_c(h, "false | true");
        assert_eq!(r4c.exit_code, 0);
        let r4d = eval_c(h, r#"echo "${PIPESTATUS[0]} ${PIPESTATUS[1]}""#);
        assert_eq!(r4d.exit_code, 0);
        assert_eq!(r4d.stdout, "1 0\n");

        // Within same pipeline, later stage sees previous PIPESTATUS before overwrite
        let r4e = eval_c(h, r#"true; true; false | echo "prev=${PIPESTATUS[0]}""#);
        assert_eq!(r4e.exit_code, 0);
        assert_eq!(r4e.stdout, "prev=0\n");

        // 5. Quoted "${PIPESTATUS[@]}" vs "${PIPESTATUS[*]}" with IFS, for-loop, and affix
        let r5_ifs = eval_c(
            h,
            r#"IFS=:; false | true; printf '%s\n' "${PIPESTATUS[*]}"; false | true; printf '[%s]\n' "${PIPESTATUS[@]}""#,
        );
        assert_eq!(r5_ifs.exit_code, 0);
        assert_eq!(r5_ifs.stdout, "1:0\n[1]\n[0]\n");

        let r5_empty_ifs = eval_c(
            h,
            r#"IFS=""; false | true; printf '%s\n' "${PIPESTATUS[*]}""#,
        );
        assert_eq!(r5_empty_ifs.exit_code, 0);
        assert_eq!(r5_empty_ifs.stdout, "10\n");

        let r5_for = eval_c(
            h,
            r#"unset IFS; grep --bogus 2>/dev/null | false | true
for c in "${PIPESTATUS[@]}"; do printf 'c=%s;' "$c"; done
echo
grep --bogus 2>/dev/null | false | true
printf '<%s>\n' "pre-${PIPESTATUS[@]}-post"
"#,
        );
        assert_eq!(r5_for.exit_code, 0);
        assert_eq!(
            r5_for.stdout,
            "c=2;c=1;c=0;\n<pre-2>\n<1>\n<0-post>\n"
        );

        // 8. Arithmetic & dynamic index
        let r8 = eval_c(
            h,
            r#"false | true
echo $(( ${PIPESTATUS[0]} + 41 )) $(( $PIPESTATUS + 41 ))
i=1
false | true
echo "${PIPESTATUS[$i]}" "${PIPESTATUS[i]}"
"#,
        );
        assert_eq!(r8.exit_code, 0, "stderr={}", r8.stderr);
        assert_eq!(r8.stdout, "42 42\n0 0\n");

        // Parse error updates PIPESTATUS to [2]
        let r_parse = eval_c(h, "echo 'unterminated");
        assert_eq!(r_parse.exit_code, 2);
        let r_parse_ps = eval_c(h, r#"echo "${PIPESTATUS[@]}""#);
        assert_eq!(r_parse_ps.stdout, "2\n");

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn pipestatus_streaming_and_set_pipefail() {
        let tmp = TempDir::new("pipefail_test");
        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // 6. Streaming fast-path pipelines (with pipefail default OFF)
        let s1 = eval_c(h, r#"false | head -1; echo "${PIPESTATUS[@]}""#);
        assert_eq!(s1.exit_code, 0);
        assert_eq!(s1.stdout, "1 0\n");

        let s2 = eval_c(h, "seq 10000 | head -3");
        assert_eq!(s2.exit_code, 0);
        assert_eq!(s2.stdout, "1\n2\n3\n");
        let s2_ps = eval_c(h, r#"echo "${PIPESTATUS[@]}""#);
        assert_eq!(s2_ps.stdout, "141 0\n");

        let s3 = eval_c(h, r#"false | true | wc -l >/dev/null; echo "${PIPESTATUS[@]}""#);
        assert_eq!(s3.exit_code, 0);
        assert_eq!(s3.stdout, "1 0 0\n");

        let s4 = eval_c(h, r#"seq 10000 | head -3 | wc -l"#);
        assert_eq!(s4.exit_code, 0);
        assert_eq!(s4.stdout.trim(), "3");
        let s4_ps = eval_c(h, r#"echo "${PIPESTATUS[@]}""#);
        assert_eq!(s4_ps.stdout, "141 0 0\n");

        let s5 = eval_c(h, r#"echo hi | grep -q hi; echo "${PIPESTATUS[@]}""#);
        assert_eq!(s5.stdout, "0 0\n");

        let s6 = eval_c(h, r#"echo hi | grep -q nope; echo "${PIPESTATUS[@]}""#);
        assert_eq!(s6.stdout, "0 1\n");

        // 7. set -o pipefail / set +o pipefail
        let def_o = eval_c(h, "set -o");
        assert_eq!(def_o.exit_code, 0);
        assert!(def_o.stdout.contains("pipefail") && def_o.stdout.contains("off"));

        let def_plus_o = eval_c(h, "set +o");
        assert_eq!(def_plus_o.exit_code, 0);
        assert_eq!(def_plus_o.stdout, "set +o pipefail\n");

        // Enable pipefail
        let en = eval_c(h, "set -o pipefail");
        assert_eq!(en.exit_code, 0);
        assert_eq!(eval_c(h, "set +o").stdout, "set -o pipefail\n");
        assert!(eval_c(h, "set -o").stdout.contains("on"));

        assert_eq!(eval_c(h, "false | true").exit_code, 1);
        assert_eq!(
            eval_c(h, "grep --bogus 2>/dev/null | false | true").exit_code,
            1
        );
        assert_eq!(eval_c(h, "grep --bogus 2>/dev/null | true").exit_code, 2);
        assert_eq!(eval_c(h, "true | true").exit_code, 0);
        assert_eq!(eval_c(h, "false | head -1").exit_code, 1);
        assert_eq!(eval_c(h, "seq 10000 | head -3").exit_code, 141);

        // Disable pipefail
        assert_eq!(eval_c(h, "set +o pipefail").exit_code, 0);
        assert_eq!(eval_c(h, "false | true").exit_code, 0);

        // Subshell isolation
        let sub = eval_c(h, "(set -o pipefail; false | true)");
        assert_eq!(sub.exit_code, 1);
        assert_eq!(eval_c(h, "false | true").exit_code, 0);
        assert_eq!(eval_c(h, "set +o").stdout, "set +o pipefail\n");

        // Streaming `set -o | head -1` and `set -o | grep -q pipefail`
        let st1 = eval_c(h, "set -o | head -1");
        assert_eq!(st1.exit_code, 0);
        assert!(st1.stdout.contains("pipefail"));
        let st2 = eval_c(h, "set -o | grep -q pipefail");
        assert_eq!(st2.exit_code, 0);

        // Error handling & atomicity (set -o pipefail -o bogus must NOT mutate pipefail)
        let err_atomic = eval_c(h, "set -o pipefail -o bogus");
        assert_eq!(err_atomic.exit_code, 1);
        assert!(err_atomic.stderr.contains("invalid option name"));
        assert_eq!(eval_c(h, "set +o").stdout, "set +o pipefail\n");

        let err_e = eval_c(h, "set -e");
        assert_eq!(err_e.exit_code, 2);
        assert!(err_e.stderr.contains("is not supported"));

        let err_pos = eval_c(h, "set -- foo");
        assert_eq!(err_pos.exit_code, 2);
        assert!(err_pos.stderr.contains("positional parameters"));

        // Compact forms and `set` with no args
        assert_eq!(eval_c(h, "set -opipefail").exit_code, 0);
        assert_eq!(eval_c(h, "false | true").exit_code, 1);
        assert_eq!(eval_c(h, "set +opipefail").exit_code, 0);
        assert_eq!(eval_c(h, "false | true").exit_code, 0);

        let r_set_list = eval_c(h, "MY_SET_TEST=hello; set");
        assert_eq!(r_set_list.exit_code, 0);
        assert!(r_set_list.stdout.contains("MY_SET_TEST=hello\n"));

        // 9. command -v set and help set
        let cmd_v = eval_c(h, "command -v set");
        assert_eq!(cmd_v.exit_code, 0);
        assert_eq!(cmd_v.stdout, "set\n");

        let help_set = eval_c(h, "help set");
        assert_eq!(help_set.exit_code, 0);
        assert!(help_set.stdout.contains("pipefail"));
        assert!(help_set.stdout.contains("PIPESTATUS"));

        unsafe { vibearbor_shell_destroy(h) };
    }

    #[test]
    fn pipestatus_compound_and_review_regressions() {
        let tmp = TempDir::new("pipestatus_reg");
        let h = create_shell(&tmp.path, None, None, ptr::null_mut());

        // Single-stage in-process compound commands preserve inner PIPESTATUS
        let r_brace = eval_c(h, r#"{ false | true; }; echo "${PIPESTATUS[@]}""#);
        assert_eq!(r_brace.exit_code, 0);
        assert_eq!(r_brace.stdout, "1 0\n");

        let r_if = eval_c(h, r#"if true; then false | true; fi; echo "${PIPESTATUS[@]}""#);
        assert_eq!(r_if.exit_code, 0);
        assert_eq!(r_if.stdout, "1 0\n");

        let r_for = eval_c(h, r#"for x in a; do false | true; done; echo "${PIPESTATUS[@]}""#);
        assert_eq!(r_for.exit_code, 0);
        assert_eq!(r_for.stdout, "1 0\n");

        // Multi-stage pipeline with compound stage overwrites PIPESTATUS; subshell isolates PIPESTATUS
        let r_pipe_compound = eval_c(h, r#"{ false | true; } | cat; echo "${PIPESTATUS[@]}""#);
        assert_eq!(r_pipe_compound.exit_code, 0);
        assert_eq!(r_pipe_compound.stdout, "0 0\n");

        let r_sub = eval_c(h, r#"(false | true); echo "${PIPESTATUS[@]}""#);
        assert_eq!(r_sub.exit_code, 0);
        assert_eq!(r_sub.stdout, "0\n");

        // Compound command under pipefail keeps both exit code and inner PIPESTATUS
        let r_brace_pf = eval_c(
            h,
            r#"(set -o pipefail; { false | true; }; echo "$?|${PIPESTATUS[*]}")"#,
        );
        assert_eq!(r_brace_pf.exit_code, 0);
        assert_eq!(r_brace_pf.stdout, "1|1 0\n");

        // Arithmetic $PIPESTATUS_FOO prefix safety and out-of-bounds ${PIPESTATUS[1]:-0}
        let r_arith = eval_c(
            h,
            r#"PIPESTATUS_FOO=7; false
echo $(( $PIPESTATUS_FOO + 3 )) $(( ${PIPESTATUS[1]:-0} + 5 ))"#,
        );
        assert_eq!(r_arith.exit_code, 0);
        assert_eq!(r_arith.stdout, "10 5\n");

        // Multibyte UTF-8 IFS with "${PIPESTATUS[*]}"
        let r_utf8_ifs = eval_c(h, r#"IFS=é; false | true; printf '%s\n' "${PIPESTATUS[*]}""#);
        assert_eq!(r_utf8_ifs.exit_code, 0);
        assert_eq!(r_utf8_ifs.stdout, "1é0\n");

        // set --, set -o pipefail -- foo atomicity, unclosed subscript, scalar array fallback
        assert_eq!(eval_c(h, "set --").exit_code, 0);
        let r_set_atom = eval_c(h, "set -o pipefail -- foo");
        assert_eq!(r_set_atom.exit_code, 2);
        assert!(r_set_atom.stderr.contains("positional parameters"));
        assert_eq!(eval_c(h, "set +o").stdout, "set +o pipefail\n");

        let r_braced_edge = eval_c(
            h,
            r#"ARR=scalar; false | true
printf '<%s>|<%s>\n' "${PIPESTATUS[0}" "${ARR[0]:-fallback}""#,
        );
        assert_eq!(r_braced_edge.exit_code, 0);
        assert_eq!(r_braced_edge.stdout, "<>|<fallback>\n");

        // Documentation of special variables and deliberately omitted builtins in help
        let help_top = eval_c(h, "help");
        assert_eq!(help_top.exit_code, 0);
        assert!(help_top.stdout.contains("PIPESTATUS"));
        assert!(help_top.stdout.contains("$?"));

        let help_limits = eval_c(h, "help limits");
        assert_eq!(help_limits.exit_code, 0);
        assert!(help_limits.stdout.contains("PIPESTATUS"));
        assert!(help_limits.stdout.contains("$?"));
        for omitted in ["exit", "return", "exec"] {
            assert!(help_limits.stdout.contains(omitted));
            let help_om = eval_c(h, &format!("help {omitted}"));
            assert_eq!(help_om.exit_code, 0);
            assert!(help_om.stdout.contains("deliberately omitted"));
        }

        unsafe { vibearbor_shell_destroy(h) };
    }
}
