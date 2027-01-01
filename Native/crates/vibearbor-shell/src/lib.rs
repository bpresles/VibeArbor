//! Embedded zero-fork POSIX shell C ABI implementation matching `vibearbor_shell_ffi.h`.

mod awk;
mod builtins;
mod diff;
mod eval;
mod gitignore;
mod jq;
mod pager;
mod parser;
mod regex_engine;
mod rtk;
mod sandbox;
mod search;
mod sed;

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

        // Static source scan ensuring zero forbidden process spawning APIs in src/.
        let src_dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
        let forbidden = [
            concat!("std::process", "::Command"),
            concat!("posix_", "spawn"),
            concat!("exec", "ve("),
            concat!("libc::", "fork"),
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
}
