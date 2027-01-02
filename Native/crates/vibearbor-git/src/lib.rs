mod cli;
mod cli_inspect;
mod history;
mod models;
mod ops;
mod remote;

use crate::cli::{execute_cli_with_options, version_string, CliOptions, CliOutput};
use crate::ops::DiffMode;
use crate::remote::AuthConfig;
use std::ffi::{c_char, CStr, CString};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::Path;
use std::sync::OnceLock;

#[repr(C)]
pub struct VibeArborGitResult {
    pub exit_code: i32,
    pub stdout_utf8: *mut c_char,
    pub stderr_utf8: *mut c_char,
}

#[repr(C)]
pub struct VibeArborGitExecResult {
    pub exit_code: i32,
    pub stdout_utf8: *mut c_char,
    pub stderr_utf8: *mut c_char,
    pub wants_pager: u8,
}

static VERSION_CSTRING: OnceLock<CString> = OnceLock::new();

fn to_cstring_sanitized(s: &str) -> CString {
    if !s.as_bytes().contains(&0) {
        if let Ok(cs) = CString::new(s) {
            return cs;
        }
    }
    let sanitized: String = s
        .chars()
        .map(|ch| if ch == '\0' { ' ' } else { ch })
        .collect();
    CString::new(sanitized).unwrap_or_else(|_| CString::new("").expect("empty CString"))
}

fn result_from_parts(exit_code: i32, stdout: &str, stderr: &str) -> VibeArborGitResult {
    VibeArborGitResult {
        exit_code,
        stdout_utf8: to_cstring_sanitized(stdout).into_raw(),
        stderr_utf8: to_cstring_sanitized(stderr).into_raw(),
    }
}

fn result_from_cli(out: CliOutput) -> VibeArborGitResult {
    result_from_parts(out.exit_code, &out.stdout, &out.stderr)
}

fn error_result(exit_code: i32, msg: &str) -> VibeArborGitResult {
    result_from_parts(exit_code, "", msg)
}

fn guarded_ffi<F>(f: F) -> VibeArborGitResult
where
    F: FnOnce() -> VibeArborGitResult,
{
    match catch_unwind(AssertUnwindSafe(f)) {
        Ok(res) => res,
        Err(_) => error_result(1, "internal panic in vibearbor-git FFI"),
    }
}

unsafe fn required_str(ptr: *const c_char, label: &str) -> Result<String, String> {
    if ptr.is_null() {
        return Err(format!("null pointer passed for '{}'", label));
    }
    CStr::from_ptr(ptr)
        .to_str()
        .map(ToOwned::to_owned)
        .map_err(|_| format!("invalid UTF-8 passed for '{}'", label))
}

unsafe fn optional_str(ptr: *const c_char, label: &str) -> Result<Option<String>, String> {
    if ptr.is_null() {
        return Ok(None);
    }
    CStr::from_ptr(ptr)
        .to_str()
        .map(|s| Some(s.to_string()))
        .map_err(|_| format!("invalid UTF-8 passed for '{}'", label))
}

#[no_mangle]
pub extern "C" fn vibearbor_git_version() -> *const c_char {
    match catch_unwind(|| {
        VERSION_CSTRING
            .get_or_init(|| to_cstring_sanitized(&version_string()))
            .as_ptr()
    }) {
        Ok(ptr) => ptr,
        Err(_) => c"vibearbor-git 0.1.0".as_ptr(),
    }
}

fn exec_result_from_parts(
    exit_code: i32,
    stdout: &str,
    stderr: &str,
    wants_pager: bool,
) -> VibeArborGitExecResult {
    VibeArborGitExecResult {
        exit_code,
        stdout_utf8: to_cstring_sanitized(stdout).into_raw(),
        stderr_utf8: to_cstring_sanitized(stderr).into_raw(),
        wants_pager: u8::from(wants_pager),
    }
}

fn guarded_exec_ffi<F>(f: F) -> VibeArborGitExecResult
where
    F: FnOnce() -> VibeArborGitExecResult,
{
    match catch_unwind(AssertUnwindSafe(f)) {
        Ok(res) => res,
        Err(_) => exec_result_from_parts(1, "", "internal panic in vibearbor-git FFI", false),
    }
}

unsafe fn parse_cli_exec_inputs(
    argc: i32,
    argv: *const *const c_char,
    cwd: *const c_char,
    ssh_privkey_pem: *const c_char,
    ssh_pubkey: *const c_char,
    https_user: *const c_char,
    https_token: *const c_char,
) -> Result<(Vec<String>, String, AuthConfig), String> {
    if argc < 0 {
        return Err("invalid negative argc".to_string());
    }
    if argc > 0 && argv.is_null() {
        return Err("null argv pointer with non-zero argc".to_string());
    }

    let cwd_str = match unsafe { required_str(cwd, "cwd") } {
        Ok(s) if !s.is_empty() => s,
        Ok(_) => return Err("empty cwd path".to_string()),
        Err(e) => return Err(e),
    };

    let mut args = Vec::with_capacity(argc as usize);
    for idx in 0..(argc as usize) {
        let arg_ptr = unsafe { *argv.add(idx) };
        args.push(unsafe { required_str(arg_ptr, "argv[i]") }?);
    }

    let auth = AuthConfig {
        ssh_privkey_pem: unsafe { optional_str(ssh_privkey_pem, "ssh_privkey_pem") }?,
        ssh_pubkey: unsafe { optional_str(ssh_pubkey, "ssh_pubkey") }?,
        https_user: unsafe { optional_str(https_user, "https_user") }?,
        https_token: unsafe { optional_str(https_token, "https_token") }?,
    };

    Ok((args, cwd_str, auth))
}

/// # Safety
/// All non-null string pointers (`argv[0..argc]`, `cwd`, and optional auth strings)
/// must point to valid, NUL-terminated C strings for the duration of this call.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_git_cli_exec(
    argc: i32,
    argv: *const *const c_char,
    cwd: *const c_char,
    ssh_privkey_pem: *const c_char,
    ssh_pubkey: *const c_char,
    https_user: *const c_char,
    https_token: *const c_char,
) -> VibeArborGitResult {
    guarded_ffi(|| {
        let (args, cwd_str, auth) = match unsafe {
            parse_cli_exec_inputs(
                argc,
                argv,
                cwd,
                ssh_privkey_pem,
                ssh_pubkey,
                https_user,
                https_token,
            )
        } {
            Ok(v) => v,
            Err(e) => return error_result(129, &e),
        };

        let out = execute_cli_with_options(
            &args,
            Path::new(&cwd_str),
            &auth,
            CliOptions::default(),
        );
        result_from_cli(out)
    })
}

/// # Safety
/// All non-null string pointers (`argv[0..argc]`, `cwd`, and optional auth strings)
/// must point to valid, NUL-terminated C strings for the duration of this call.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_git_cli_exec_ex(
    argc: i32,
    argv: *const *const c_char,
    cwd: *const c_char,
    ssh_privkey_pem: *const c_char,
    ssh_pubkey: *const c_char,
    https_user: *const c_char,
    https_token: *const c_char,
    stdout_is_tty: u8,
    no_color: u8,
    term_cols: u16,
    pager_policy: u8,
) -> VibeArborGitExecResult {
    guarded_exec_ffi(|| {
        let (args, cwd_str, auth) = match unsafe {
            parse_cli_exec_inputs(
                argc,
                argv,
                cwd,
                ssh_privkey_pem,
                ssh_pubkey,
                https_user,
                https_token,
            )
        } {
            Ok(v) => v,
            Err(e) => return exec_result_from_parts(129, "", &e, false),
        };

        let opts = CliOptions {
            stdout_is_tty: stdout_is_tty != 0,
            no_color: no_color != 0,
            term_cols: if term_cols == 0 { 80 } else { term_cols },
            pager_policy,
        };
        let out = execute_cli_with_options(&args, Path::new(&cwd_str), &auth, opts);
        exec_result_from_parts(out.exit_code, &out.stdout, &out.stderr, out.wants_pager)
    })
}

/// # Safety
/// `repo_path` must be null or point to a valid, NUL-terminated C string.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_git_status_json(repo_path: *const c_char) -> VibeArborGitResult {
    guarded_ffi(|| {
        let path_str = match unsafe { required_str(repo_path, "repo_path") } {
            Ok(s) if !s.is_empty() => s,
            Ok(_) => return error_result(1, "empty repo_path"),
            Err(e) => return error_result(1, &e),
        };

        let repo = match ops::open_repo(Path::new(&path_str)) {
            Ok(r) => r,
            Err(e) => return error_result(1, &e),
        };
        let status = match ops::repo_status(&repo) {
            Ok(s) => s,
            Err(e) => return error_result(1, &e),
        };
        match serde_json::to_string(&status) {
            Ok(json) => result_from_parts(0, &json, ""),
            Err(e) => error_result(1, &format!("failed to serialize status JSON: {}", e)),
        }
    })
}

/// # Safety
/// `repo_path` and non-null `file_path` must point to valid, NUL-terminated C strings.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_git_diff_json(
    repo_path: *const c_char,
    file_path: *const c_char,
) -> VibeArborGitResult {
    guarded_ffi(|| {
        let path_str = match unsafe { required_str(repo_path, "repo_path") } {
            Ok(s) if !s.is_empty() => s,
            Ok(_) => return error_result(1, "empty repo_path"),
            Err(e) => return error_result(1, &e),
        };
        let file_str = match unsafe { optional_str(file_path, "file_path") } {
            Ok(v) => v,
            Err(e) => return error_result(1, &e),
        };

        let repo = match ops::open_repo(Path::new(&path_str)) {
            Ok(r) => r,
            Err(e) => return error_result(1, &e),
        };
        let entries =
            match ops::repo_diff(&repo, file_str.as_deref(), DiffMode::HeadToWorkdirWithIndex) {
                Ok(d) => d,
                Err(e) => return error_result(1, &e),
            };
        match serde_json::to_string(&entries) {
            Ok(json) => result_from_parts(0, &json, ""),
            Err(e) => error_result(1, &format!("failed to serialize diff JSON: {}", e)),
        }
    })
}

/// # Safety
/// `repo_path` must be null or point to a valid, NUL-terminated C string.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_git_worktree_list_json(
    repo_path: *const c_char,
) -> VibeArborGitResult {
    guarded_ffi(|| {
        let path_str = match unsafe { required_str(repo_path, "repo_path") } {
            Ok(s) if !s.is_empty() => s,
            Ok(_) => return error_result(1, "empty repo_path"),
            Err(e) => return error_result(1, &e),
        };

        let worktrees = match ops::worktree_list(Path::new(&path_str)) {
            Ok(w) => w,
            Err(e) => return error_result(1, &e),
        };
        match serde_json::to_string(&worktrees) {
            Ok(json) => result_from_parts(0, &json, ""),
            Err(e) => error_result(1, &format!("failed to serialize worktree list JSON: {}", e)),
        }
    })
}

/// # Safety
/// `repo_path`, `name`, `worktree_path`, and `branch` must be null or valid NUL-terminated C strings.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_git_worktree_add(
    repo_path: *const c_char,
    name: *const c_char,
    worktree_path: *const c_char,
    branch: *const c_char,
    create_branch: u8,
) -> VibeArborGitResult {
    guarded_ffi(|| {
        let repo_str = match unsafe { required_str(repo_path, "repo_path") } {
            Ok(s) => s,
            Err(e) => return error_result(1, &e),
        };
        let name_str = match unsafe { required_str(name, "name") } {
            Ok(s) => s,
            Err(e) => return error_result(1, &e),
        };
        let wt_path_str = match unsafe { required_str(worktree_path, "worktree_path") } {
            Ok(s) => s,
            Err(e) => return error_result(1, &e),
        };
        let branch_str = match unsafe { required_str(branch, "branch") } {
            Ok(s) => s,
            Err(e) => return error_result(1, &e),
        };

        match ops::worktree_add(
            Path::new(&repo_str),
            &name_str,
            Path::new(&wt_path_str),
            &branch_str,
            create_branch != 0,
        ) {
            Ok(()) => result_from_parts(0, "", ""),
            Err(e) => error_result(1, &e),
        }
    })
}

/// # Safety
/// `repo_path` and `name` must be null or valid NUL-terminated C strings.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_git_worktree_remove(
    repo_path: *const c_char,
    name: *const c_char,
    force: u8,
) -> VibeArborGitResult {
    guarded_ffi(|| {
        let repo_str = match unsafe { required_str(repo_path, "repo_path") } {
            Ok(s) => s,
            Err(e) => return error_result(1, &e),
        };
        let name_str = match unsafe { required_str(name, "name") } {
            Ok(s) => s,
            Err(e) => return error_result(1, &e),
        };

        match ops::worktree_remove(Path::new(&repo_str), &name_str, force != 0) {
            Ok(()) => result_from_parts(0, "", ""),
            Err(e) => error_result(1, &e),
        }
    })
}

/// # Safety
/// `repo_path` must be null or point to a valid, NUL-terminated C string.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_git_refs_json(repo_path: *const c_char) -> VibeArborGitResult {
    guarded_ffi(|| {
        let path_str = match unsafe { required_str(repo_path, "repo_path") } {
            Ok(s) if !s.is_empty() => s,
            Ok(_) => return error_result(1, "empty repo_path"),
            Err(e) => return error_result(1, &e),
        };

        let repo = match ops::open_repo(Path::new(&path_str)) {
            Ok(r) => r,
            Err(e) => return error_result(1, &e),
        };
        let refs = match history::list_refs(&repo) {
            Ok(r) => r,
            Err(e) => return error_result(1, &e),
        };
        match serde_json::to_string(&refs) {
            Ok(json) => result_from_parts(0, &json, ""),
            Err(e) => error_result(1, &format!("failed to serialize refs JSON: {}", e)),
        }
    })
}

/// # Safety
/// `repo_path` and non-null `ref_filter` must point to valid, NUL-terminated C strings.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_git_log_graph_json(
    repo_path: *const c_char,
    ref_filter: *const c_char,
    all_refs: u8,
    sort_mode: u8,
    skip: u32,
    limit: u32,
) -> VibeArborGitResult {
    guarded_ffi(|| {
        let path_str = match unsafe { required_str(repo_path, "repo_path") } {
            Ok(s) if !s.is_empty() => s,
            Ok(_) => return error_result(1, "empty repo_path"),
            Err(e) => return error_result(1, &e),
        };
        let ref_str = match unsafe { optional_str(ref_filter, "ref_filter") } {
            Ok(v) => v,
            Err(e) => return error_result(1, &e),
        };

        let repo = match ops::open_repo(Path::new(&path_str)) {
            Ok(r) => r,
            Err(e) => return error_result(1, &e),
        };
        let page = match history::log_graph(
            &repo,
            ref_str.as_deref(),
            all_refs != 0,
            sort_mode,
            skip as usize,
            limit as usize,
        ) {
            Ok(p) => p,
            Err(e) => return error_result(1, &e),
        };
        match serde_json::to_string(&page) {
            Ok(json) => result_from_parts(0, &json, ""),
            Err(e) => error_result(1, &format!("failed to serialize log graph JSON: {}", e)),
        }
    })
}

/// # Safety
/// `repo_path` and `oid_hex` must be null or point to valid, NUL-terminated C strings.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_git_commit_detail_json(
    repo_path: *const c_char,
    oid_hex: *const c_char,
    parent_index: u32,
) -> VibeArborGitResult {
    guarded_ffi(|| {
        let path_str = match unsafe { required_str(repo_path, "repo_path") } {
            Ok(s) if !s.is_empty() => s,
            Ok(_) => return error_result(1, "empty repo_path"),
            Err(e) => return error_result(1, &e),
        };
        let oid_str = match unsafe { required_str(oid_hex, "oid_hex") } {
            Ok(s) if !s.is_empty() => s,
            Ok(_) => return error_result(1, "empty oid_hex"),
            Err(e) => return error_result(1, &e),
        };

        let repo = match ops::open_repo(Path::new(&path_str)) {
            Ok(r) => r,
            Err(e) => return error_result(1, &e),
        };
        let detail = match history::commit_detail(&repo, &oid_str, parent_index as usize) {
            Ok(d) => d,
            Err(e) => return error_result(1, &e),
        };
        match serde_json::to_string(&detail) {
            Ok(json) => result_from_parts(0, &json, ""),
            Err(e) => error_result(1, &format!("failed to serialize commit detail JSON: {}", e)),
        }
    })
}

#[no_mangle]
pub extern "C" fn vibearbor_git_result_free(result: VibeArborGitResult) {
    let _ = catch_unwind(AssertUnwindSafe(|| unsafe {
        if !result.stdout_utf8.is_null() {
            drop(CString::from_raw(result.stdout_utf8));
        }
        if !result.stderr_utf8.is_null() {
            drop(CString::from_raw(result.stderr_utf8));
        }
    }));
}

#[no_mangle]
pub extern "C" fn vibearbor_git_exec_result_free(result: VibeArborGitExecResult) {
    let _ = catch_unwind(AssertUnwindSafe(|| unsafe {
        if !result.stdout_utf8.is_null() {
            drop(CString::from_raw(result.stdout_utf8));
        }
        if !result.stderr_utf8.is_null() {
            drop(CString::from_raw(result.stderr_utf8));
        }
    }));
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::path::PathBuf;
    use std::ptr;
    use std::sync::atomic::{AtomicU64, Ordering};

    static TEMP_COUNTER: AtomicU64 = AtomicU64::new(0);

    struct TempDir {
        path: PathBuf,
    }

    impl TempDir {
        fn new(prefix: &str) -> Self {
            let id = TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
            let dir = std::env::temp_dir().join(format!(
                "vibearbor_git_test_{}_{}_{}",
                prefix,
                std::process::id(),
                id
            ));
            let _ = fs::remove_dir_all(&dir);
            fs::create_dir_all(&dir).expect("create temp dir");
            Self { path: dir }
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.path);
        }
    }

    fn run_cli(cwd: &Path, args: &[&str]) -> (i32, String, String) {
        let c_args: Vec<CString> = args
            .iter()
            .map(|a| CString::new(*a).expect("arg CString"))
            .collect();
        let ptrs: Vec<*const c_char> = c_args.iter().map(|c| c.as_ptr()).collect();
        let c_cwd = CString::new(cwd.to_str().expect("utf8 path")).expect("cwd CString");

        let res = unsafe {
            vibearbor_git_cli_exec(
                ptrs.len() as i32,
                ptrs.as_ptr(),
                c_cwd.as_ptr(),
                ptr::null(),
                ptr::null(),
                ptr::null(),
                ptr::null(),
            )
        };
        let code = res.exit_code;
        let stdout = unsafe { CStr::from_ptr(res.stdout_utf8) }
            .to_string_lossy()
            .into_owned();
        let stderr = unsafe { CStr::from_ptr(res.stderr_utf8) }
            .to_string_lossy()
            .into_owned();
        vibearbor_git_result_free(res);
        (code, stdout, stderr)
    }

    fn unpack_result(res: VibeArborGitResult) -> (i32, String, String) {
        let code = res.exit_code;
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
        vibearbor_git_result_free(res);
        (code, stdout, stderr)
    }

    #[test]
    fn test_version_and_null_safety() {
        let ver_ptr = vibearbor_git_version();
        assert!(!ver_ptr.is_null());
        let ver = unsafe { CStr::from_ptr(ver_ptr) }.to_str().unwrap();
        assert!(ver.contains("vibearbor-git"));
        assert!(ver.contains("https=yes"));
        assert!(ver.contains("ssh=yes"));

        let (code, _, stderr) = unsafe { unpack_result(vibearbor_git_status_json(ptr::null())) };
        assert_ne!(code, 0);
        assert!(stderr.contains("null pointer"));

        let (code, _, _) =
            unsafe { unpack_result(vibearbor_git_diff_json(ptr::null(), ptr::null())) };
        assert_ne!(code, 0);

        let (code, _, _) = unsafe { unpack_result(vibearbor_git_worktree_list_json(ptr::null())) };
        assert_ne!(code, 0);

        let (code, _, _) = unsafe {
            unpack_result(vibearbor_git_worktree_add(
                ptr::null(),
                ptr::null(),
                ptr::null(),
                ptr::null(),
                1,
            ))
        };
        assert_ne!(code, 0);

        let (code, _, _) =
            unsafe { unpack_result(vibearbor_git_worktree_remove(ptr::null(), ptr::null(), 0)) };
        assert_ne!(code, 0);

        let c_cwd = CString::new("/tmp").unwrap();
        let (code, _, stderr) = unsafe {
            unpack_result(vibearbor_git_cli_exec(
                -1,
                ptr::null(),
                c_cwd.as_ptr(),
                ptr::null(),
                ptr::null(),
                ptr::null(),
                ptr::null(),
            ))
        };
        assert_eq!(code, 129);
        assert!(stderr.contains("negative argc"));

        let (code, _, stderr) = unsafe {
            unpack_result(vibearbor_git_cli_exec(
                1,
                ptr::null(),
                c_cwd.as_ptr(),
                ptr::null(),
                ptr::null(),
                ptr::null(),
                ptr::null(),
            ))
        };
        assert_eq!(code, 129);
        assert!(stderr.contains("null argv"));

        let bad_argv = [ptr::null::<c_char>()];
        let (code, _, _) = unsafe {
            unpack_result(vibearbor_git_cli_exec(
                1,
                bad_argv.as_ptr(),
                c_cwd.as_ptr(),
                ptr::null(),
                ptr::null(),
                ptr::null(),
                ptr::null(),
            ))
        };
        assert_eq!(code, 129);

        vibearbor_git_result_free(VibeArborGitResult {
            exit_code: 0,
            stdout_utf8: ptr::null_mut(),
            stderr_utf8: ptr::null_mut(),
        });
    }

    #[test]
    fn test_history_ffi_null_and_invalid_utf8_safety_and_json_roundtrip() {
        let bad_utf8: [u8; 3] = [0xff, 0xfe, 0x00];
        let bad_ptr = bad_utf8.as_ptr() as *const c_char;
        let valid_tmp = CString::new("/tmp").unwrap();

        // Null pointer checks
        let (code, _, stderr) = unsafe { unpack_result(vibearbor_git_refs_json(ptr::null())) };
        assert_ne!(code, 0);
        assert!(stderr.contains("null pointer"));

        let (code, _, stderr) = unsafe {
            unpack_result(vibearbor_git_log_graph_json(
                ptr::null(),
                ptr::null(),
                1,
                1,
                0,
                50,
            ))
        };
        assert_ne!(code, 0);
        assert!(stderr.contains("null pointer"));

        let (code, _, stderr) = unsafe {
            unpack_result(vibearbor_git_commit_detail_json(
                ptr::null(),
                ptr::null(),
                0,
            ))
        };
        assert_ne!(code, 0);
        assert!(stderr.contains("null pointer"));

        let (code, _, stderr) = unsafe {
            unpack_result(vibearbor_git_commit_detail_json(
                valid_tmp.as_ptr(),
                ptr::null(),
                0,
            ))
        };
        assert_ne!(code, 0);
        assert!(stderr.contains("null pointer"));

        // Invalid UTF-8 checks
        let (code, _, stderr) = unsafe { unpack_result(vibearbor_git_refs_json(bad_ptr)) };
        assert_ne!(code, 0);
        assert!(stderr.contains("invalid UTF-8"));

        let (code, _, stderr) = unsafe {
            unpack_result(vibearbor_git_log_graph_json(
                bad_ptr,
                ptr::null(),
                1,
                1,
                0,
                50,
            ))
        };
        assert_ne!(code, 0);
        assert!(stderr.contains("invalid UTF-8"));

        let (code, _, stderr) = unsafe {
            unpack_result(vibearbor_git_log_graph_json(
                valid_tmp.as_ptr(),
                bad_ptr,
                1,
                1,
                0,
                50,
            ))
        };
        assert_ne!(code, 0);
        assert!(stderr.contains("invalid UTF-8"));

        let (code, _, stderr) = unsafe {
            unpack_result(vibearbor_git_commit_detail_json(
                bad_ptr,
                valid_tmp.as_ptr(),
                0,
            ))
        };
        assert_ne!(code, 0);
        assert!(stderr.contains("invalid UTF-8"));

        let (code, _, stderr) = unsafe {
            unpack_result(vibearbor_git_commit_detail_json(
                valid_tmp.as_ptr(),
                bad_ptr,
                0,
            ))
        };
        assert_ne!(code, 0);
        assert!(stderr.contains("invalid UTF-8"));

        // Empty repo_path & oid_hex checks
        let c_empty = CString::new("").unwrap();
        let (code, _, stderr) = unsafe { unpack_result(vibearbor_git_refs_json(c_empty.as_ptr())) };
        assert_ne!(code, 0);
        assert!(stderr.contains("empty repo_path"));

        let (code, _, stderr) = unsafe {
            unpack_result(vibearbor_git_commit_detail_json(
                valid_tmp.as_ptr(),
                c_empty.as_ptr(),
                0,
            ))
        };
        assert_ne!(code, 0);
        assert!(stderr.contains("empty oid_hex"));

        // End-to-end FFI JSON schema check on a real repo
        let tmp = TempDir::new("history_ffi");
        let repo_dir = tmp.path.join("repo");
        assert_eq!(
            run_cli(
                &tmp.path,
                &["init", "-b", "main", repo_dir.to_str().unwrap()]
            )
            .0,
            0
        );
        fs::write(repo_dir.join("file.txt"), "hello\n").unwrap();
        assert_eq!(run_cli(&repo_dir, &["add", "file.txt"]).0, 0);
        assert_eq!(run_cli(&repo_dir, &["commit", "-m", "init"]).0, 0);

        let c_repo = CString::new(repo_dir.to_str().unwrap()).unwrap();
        let (code, refs_json, err) =
            unsafe { unpack_result(vibearbor_git_refs_json(c_repo.as_ptr())) };
        assert_eq!(code, 0, "refs_json failed: {err}");
        let refs_val: serde_json::Value = serde_json::from_str(&refs_json).unwrap();
        assert_eq!(refs_val["headBranch"], "main");
        assert_eq!(refs_val["isDetached"], false);
        let head_oid = refs_val["headOID"].as_str().unwrap().to_string();
        assert_eq!(head_oid.len(), 40);
        assert_eq!(refs_val["refs"][0]["kind"], "localBranch");
        assert_eq!(refs_val["refs"][0]["targetOID"], head_oid);

        let (code, graph_json, err) = unsafe {
            unpack_result(vibearbor_git_log_graph_json(
                c_repo.as_ptr(),
                ptr::null(),
                1,
                1,
                0,
                50,
            ))
        };
        assert_eq!(code, 0, "log_graph_json failed: {err}");
        let graph_val: serde_json::Value = serde_json::from_str(&graph_json).unwrap();
        assert_eq!(graph_val["hasMore"], false);
        assert_eq!(graph_val["nextSkip"], 1);
        assert_eq!(graph_val["headOID"], head_oid);
        assert_eq!(graph_val["commits"][0]["oid"], head_oid);
        assert_eq!(graph_val["commits"][0]["shortOID"].as_str().unwrap().len(), 7);
        assert!(graph_val["commits"][0]["parentOIDs"].is_array());

        let c_oid = CString::new(head_oid.clone()).unwrap();
        let (code, detail_json, err) = unsafe {
            unpack_result(vibearbor_git_commit_detail_json(
                c_repo.as_ptr(),
                c_oid.as_ptr(),
                0,
            ))
        };
        assert_eq!(code, 0, "commit_detail_json failed: {err}");
        let detail_val: serde_json::Value = serde_json::from_str(&detail_json).unwrap();
        assert_eq!(detail_val["commit"]["oid"], head_oid);
        assert_eq!(detail_val["truncated"], false);
        assert_eq!(detail_val["files"][0]["path"], "file.txt");
    }

    #[test]
    fn test_full_lifecycle_and_json_apis() {
        let tmp = TempDir::new("lifecycle");
        let repo_dir = tmp.path.join("repo");

        let (code, _, err) = run_cli(
            &tmp.path,
            &["init", "-b", "main", repo_dir.to_str().unwrap()],
        );
        assert_eq!(code, 0, "init failed: {err}");

        fs::write(repo_dir.join("README.md"), "hello\n").unwrap();
        let (code, out, _) = run_cli(&repo_dir, &["status", "--porcelain"]);
        assert_eq!(code, 0);
        assert!(out.contains("?? README.md"));

        let (code, _, err) = run_cli(&repo_dir, &["add", "README.md"]);
        assert_eq!(code, 0, "add failed: {err}");

        let (code, _, err) = run_cli(&repo_dir, &["commit", "-m", "initial commit"]);
        assert_eq!(code, 0, "commit failed: {err}");

        fs::write(repo_dir.join("README.md"), "hello\nworld\n").unwrap();
        fs::write(repo_dir.join("notes.txt"), "untracked\n").unwrap();

        let (code, diff_out, err) = run_cli(&repo_dir, &["diff"]);
        assert_eq!(code, 0, "diff failed: {err}");
        assert!(diff_out.contains("+world"));

        let (code, log_out, err) = run_cli(&repo_dir, &["log", "--oneline", "-n", "5"]);
        assert_eq!(code, 0, "log failed: {err}");
        assert!(log_out.contains("initial commit"));

        let c_repo = CString::new(repo_dir.to_str().unwrap()).unwrap();
        let (code, status_json, err) =
            unsafe { unpack_result(vibearbor_git_status_json(c_repo.as_ptr())) };
        assert_eq!(code, 0, "status_json failed: {err}");
        let status_val: serde_json::Value = serde_json::from_str(&status_json).unwrap();
        assert_eq!(status_val["branch"], "main");
        assert_eq!(status_val["isDetached"], false);
        assert!(status_val["headOID"].as_str().unwrap().len() == 40);
        let changes = status_val["changes"].as_array().unwrap();
        assert!(changes.iter().any(|c| c["path"] == "README.md"
            && c["status"] == "modified"
            && c["staged"] == false));
        assert!(changes.iter().any(|c| c["path"] == "notes.txt"
            && c["status"] == "untracked"
            && c["staged"] == false));

        let c_file = CString::new("README.md").unwrap();
        let (code, diff_json, err) =
            unsafe { unpack_result(vibearbor_git_diff_json(c_repo.as_ptr(), c_file.as_ptr())) };
        assert_eq!(code, 0, "diff_json failed: {err}");
        let diff_arr: serde_json::Value = serde_json::from_str(&diff_json).unwrap();
        let entries = diff_arr.as_array().unwrap();
        assert_eq!(entries.len(), 1);
        assert_eq!(entries[0]["path"], "README.md");
        assert!(entries[0].get("oldPath").is_some());
        assert_eq!(entries[0]["additions"], 1);
        assert_eq!(entries[0]["deletions"], 0);
        assert!(entries[0]["patch"].as_str().unwrap().contains("+world"));
    }

    #[test]
    fn test_worktrees_parallel_commits_and_json() {
        let tmp = TempDir::new("worktrees");
        let main_dir = tmp.path.join("main-repo");
        let wt_dir = tmp.path.join("wt-feat-x");

        assert_eq!(
            run_cli(
                &tmp.path,
                &["init", "-b", "main", main_dir.to_str().unwrap()]
            )
            .0,
            0
        );
        fs::write(main_dir.join("base.txt"), "base\n").unwrap();
        assert_eq!(run_cli(&main_dir, &["add", "-A"]).0, 0);
        assert_eq!(run_cli(&main_dir, &["commit", "-m", "base"]).0, 0);

        let (code, _, err) = run_cli(
            &main_dir,
            &["worktree", "add", "-b", "feat/x", wt_dir.to_str().unwrap()],
        );
        assert_eq!(code, 0, "worktree add failed: {err}");
        assert!(wt_dir.join("base.txt").exists());

        let (code, list_out, err) = run_cli(&main_dir, &["worktree", "list", "--porcelain"]);
        assert_eq!(code, 0, "worktree list failed: {err}");
        assert!(list_out.contains("branch refs/heads/main"));
        assert!(list_out.contains("branch refs/heads/feat/x"));

        // Parallel independent commits in main and linked worktree
        fs::write(main_dir.join("main_only.txt"), "main\n").unwrap();
        assert_eq!(run_cli(&main_dir, &["add", "main_only.txt"]).0, 0);
        assert_eq!(run_cli(&main_dir, &["commit", "-m", "main commit"]).0, 0);

        fs::write(wt_dir.join("feat_only.txt"), "feat\n").unwrap();
        assert_eq!(run_cli(&wt_dir, &["add", "feat_only.txt"]).0, 0);
        assert_eq!(run_cli(&wt_dir, &["commit", "-m", "feat commit"]).0, 0);

        assert!(!main_dir.join("feat_only.txt").exists());
        assert!(!wt_dir.join("main_only.txt").exists());

        let c_main = CString::new(main_dir.to_str().unwrap()).unwrap();
        let (code, wt_json, err) =
            unsafe { unpack_result(vibearbor_git_worktree_list_json(c_main.as_ptr())) };
        assert_eq!(code, 0, "worktree_list_json failed: {err}");
        let wt_arr: serde_json::Value = serde_json::from_str(&wt_json).unwrap();
        let wts = wt_arr.as_array().unwrap();
        assert_eq!(wts.len(), 2);
        assert!(wts
            .iter()
            .any(|w| w["isMain"] == true && w["branch"] == "main"));
        assert!(wts
            .iter()
            .any(|w| w["isMain"] == false && w["branch"] == "feat/x" && w["isLocked"] == false));

        let (code, _, err) = run_cli(&main_dir, &["worktree", "remove", wt_dir.to_str().unwrap()]);
        assert_eq!(code, 0, "worktree remove failed: {err}");
        assert!(!wt_dir.exists());

        let (code, wt_json_after, _) =
            unsafe { unpack_result(vibearbor_git_worktree_list_json(c_main.as_ptr())) };
        assert_eq!(code, 0);
        let wts_after: serde_json::Value = serde_json::from_str(&wt_json_after).unwrap();
        assert_eq!(wts_after.as_array().unwrap().len(), 1);

        // Direct FFI worktree_add and worktree_remove
        let wt_direct_dir = tmp.path.join("wt-direct");
        let c_name = CString::new("wt-direct").unwrap();
        let c_wt_path = CString::new(wt_direct_dir.to_str().unwrap()).unwrap();
        let c_branch = CString::new("feat/direct").unwrap();
        let (code, _, err) = unsafe {
            unpack_result(vibearbor_git_worktree_add(
                c_main.as_ptr(),
                c_name.as_ptr(),
                c_wt_path.as_ptr(),
                c_branch.as_ptr(),
                1,
            ))
        };
        assert_eq!(code, 0, "ffi worktree_add failed: {err}");
        assert!(wt_direct_dir.join("base.txt").exists());

        let (code, _, err) = unsafe {
            unpack_result(vibearbor_git_worktree_remove(
                c_main.as_ptr(),
                c_name.as_ptr(),
                0,
            ))
        };
        assert_eq!(code, 0, "ffi worktree_remove failed: {err}");
        assert!(!wt_direct_dir.exists());
    }

    #[test]
    fn test_clone_fetch_push_and_ssh_unavailable_error() {
        let tmp = TempDir::new("remote");
        let bare_dir = tmp.path.join("remote.git");
        let repo1 = tmp.path.join("repo1");
        let repo2 = tmp.path.join("repo2");

        assert_eq!(
            run_cli(
                &tmp.path,
                &["init", "--bare", "-b", "main", bare_dir.to_str().unwrap()]
            )
            .0,
            0
        );
        let remote_url = format!("file://{}", bare_dir.display());

        assert_eq!(
            run_cli(&tmp.path, &["init", "-b", "main", repo1.to_str().unwrap()]).0,
            0
        );
        fs::write(repo1.join("a.txt"), "v1\n").unwrap();
        assert_eq!(run_cli(&repo1, &["add", "a.txt"]).0, 0);
        assert_eq!(run_cli(&repo1, &["commit", "-m", "v1"]).0, 0);
        assert_eq!(
            run_cli(&repo1, &["remote", "add", "origin", &remote_url]).0,
            0
        );
        let (code, _, err) = run_cli(&repo1, &["push", "-u", "origin", "main"]);
        assert_eq!(code, 0, "push failed: {err}");

        let (code, _, err) = run_cli(&tmp.path, &["clone", &remote_url, repo2.to_str().unwrap()]);
        assert_eq!(code, 0, "clone failed: {err}");
        assert_eq!(fs::read_to_string(repo2.join("a.txt")).unwrap(), "v1\n");

        // Second commit pushed from repo1, fetched & pulled in repo2
        fs::write(repo1.join("a.txt"), "v2\n").unwrap();
        assert_eq!(run_cli(&repo1, &["add", "a.txt"]).0, 0);
        assert_eq!(run_cli(&repo1, &["commit", "-m", "v2"]).0, 0);
        assert_eq!(run_cli(&repo1, &["push", "origin", "main"]).0, 0);

        let (code, _, err) = run_cli(&repo2, &["fetch", "origin"]);
        assert_eq!(code, 0, "fetch failed: {err}");
        let (code, _, err) = run_cli(&repo2, &["pull", "origin", "main"]);
        assert_eq!(code, 0, "pull failed: {err}");
        assert_eq!(fs::read_to_string(repo2.join("a.txt")).unwrap(), "v2\n");

        // Verify clear error when SSH URL is requested without an SSH key configured
        let (code, _, err) = run_cli(&tmp.path, &["clone", "git@github.com:org/repo.git"]);
        assert_ne!(code, 0);
        assert!(
            err.contains("SSH authentication required")
                || err.contains("SSH host key")
                || err.contains("failed to resolve")
                || err.contains("failed to connect")
                || err.contains("SSH"),
            "unexpected ssh error without key: {err}"
        );
        assert!(
            !err.contains("SSH transport unavailable"),
            "SSH transport must be enabled: {err}"
        );
    }

    #[test]
    fn test_porcelain_commands_branch_switch_revparse_tag_reset_stash() {
        let tmp = TempDir::new("porcelain");
        let repo = tmp.path.join("r");
        assert_eq!(
            run_cli(&tmp.path, &["init", "-b", "main", repo.to_str().unwrap()]).0,
            0
        );
        fs::write(repo.join("f.txt"), "1\n").unwrap();
        assert_eq!(run_cli(&repo, &["add", "."]).0, 0);
        assert_eq!(run_cli(&repo, &["commit", "-m", "c1"]).0, 0);

        assert_eq!(run_cli(&repo, &["switch", "-c", "dev"]).0, 0);
        let (code, abbrev, _) = run_cli(&repo, &["rev-parse", "--abbrev-ref", "HEAD"]);
        assert_eq!(code, 0);
        assert_eq!(abbrev.trim(), "dev");

        assert_eq!(run_cli(&repo, &["tag", "v0.1.0"]).0, 0);
        let (code, tags, _) = run_cli(&repo, &["tag"]);
        assert_eq!(code, 0);
        assert!(tags.contains("v0.1.0"));

        fs::write(repo.join("f.txt"), "2\n").unwrap();
        assert_eq!(run_cli(&repo, &["stash", "push"]).0, 0);
        assert_eq!(fs::read_to_string(repo.join("f.txt")).unwrap(), "1\n");
        let (code, stash_list, _) = run_cli(&repo, &["stash", "list"]);
        assert_eq!(code, 0);
        assert!(stash_list.contains("stash@{0}"));
        assert_eq!(run_cli(&repo, &["stash", "pop"]).0, 0);
        assert_eq!(fs::read_to_string(repo.join("f.txt")).unwrap(), "2\n");

        assert_eq!(run_cli(&repo, &["reset", "--hard", "HEAD"]).0, 0);
        assert_eq!(fs::read_to_string(repo.join("f.txt")).unwrap(), "1\n");
    }

    #[test]
    fn test_global_c_config_override_and_strip_prefix_message() {
        let tmp = TempDir::new("config_override");
        let repo_dir = tmp.path.join("r");
        assert_eq!(
            run_cli(
                &tmp.path,
                &["init", "-b", "main", repo_dir.to_str().unwrap()]
            )
            .0,
            0
        );
        fs::write(repo_dir.join("a.txt"), "one\n").unwrap();
        assert_eq!(run_cli(&repo_dir, &["add", "a.txt"]).0, 0);

        let (code, _, err) = run_cli(
            &repo_dir,
            &[
                "-c",
                "user.name=Test",
                "-c",
                "user.email=t@example.com",
                "commit",
                "-m",
                "msg",
            ],
        );
        assert_eq!(code, 0, "commit with -c failed: {err}");

        let repo = git2::Repository::open(&repo_dir).unwrap();
        let head_commit = repo.head().unwrap().peel_to_commit().unwrap();
        assert_eq!(head_commit.author().name().ok(), Some("Test"));
        assert_eq!(head_commit.author().email().ok(), Some("t@example.com"));
        assert_eq!(head_commit.committer().name().ok(), Some("Test"));
        assert_eq!(head_commit.committer().email().ok(), Some("t@example.com"));

        // Inline -c<key>=<val> and inline -m-mhello (strip_prefix preserves leading -m)
        fs::write(repo_dir.join("a.txt"), "two\n").unwrap();
        assert_eq!(run_cli(&repo_dir, &["add", "a.txt"]).0, 0);
        let (code, _, err) = run_cli(
            &repo_dir,
            &[
                "-cuser.name=Inline Name",
                "-cuser.email=inline@example.com",
                "commit",
                "-m-mhello",
            ],
        );
        assert_eq!(code, 0, "inline commit failed: {err}");

        let commit2 = repo.head().unwrap().peel_to_commit().unwrap();
        assert_eq!(commit2.author().name().ok(), Some("Inline Name"));
        assert_eq!(commit2.author().email().ok(), Some("inline@example.com"));
        assert_eq!(commit2.message().ok(), Some("-mhello"));

        // Separate -m "-mhello" form as well
        fs::write(repo_dir.join("a.txt"), "three\n").unwrap();
        assert_eq!(run_cli(&repo_dir, &["add", "a.txt"]).0, 0);
        let (code, _, err) = run_cli(&repo_dir, &["commit", "-m", "-mhello"]);
        assert_eq!(code, 0, "commit -m -mhello failed: {err}");
        let commit3 = repo.head().unwrap().peel_to_commit().unwrap();
        assert_eq!(commit3.message().ok(), Some("-mhello"));
    }

    #[test]
    fn test_cli_rejects_plaintext_http_with_token() {
        let tmp = TempDir::new("http_tls");
        let c_cwd = CString::new(tmp.path.to_str().unwrap()).unwrap();
        let c_token = CString::new("ghp_super_secret").unwrap();
        let args = ["clone", "http://example.com/org/repo.git"];
        let c_args: Vec<CString> = args.iter().map(|a| CString::new(*a).unwrap()).collect();
        let ptrs: Vec<*const c_char> = c_args.iter().map(|c| c.as_ptr()).collect();

        let (code, _, err) = unpack_result(unsafe {
            vibearbor_git_cli_exec(
                ptrs.len() as i32,
                ptrs.as_ptr(),
                c_cwd.as_ptr(),
                ptr::null(),
                ptr::null(),
                ptr::null(),
                c_token.as_ptr(),
            )
        });
        assert_ne!(code, 0);
        assert!(
            err.contains("Refusing to send HTTPS token over plaintext http://"),
            "expected TLS error, got: {err}"
        );
    }

    #[test]
    fn test_worktree_add_remote_branch_creates_local_tracking_branch_and_rejects_checked_out() {
        let tmp = TempDir::new("wt_remote_guard");
        let bare_dir = tmp.path.join("remote.git");
        let seed_dir = tmp.path.join("seed");
        let local_dir = tmp.path.join("local");

        assert_eq!(
            run_cli(
                &tmp.path,
                &["init", "--bare", "-b", "main", bare_dir.to_str().unwrap()]
            )
            .0,
            0
        );
        let remote_url = format!("file://{}", bare_dir.display());

        // Seed repo creates `main` and `feat/remote-only`, pushing both to bare origin
        assert_eq!(
            run_cli(
                &tmp.path,
                &["init", "-b", "main", seed_dir.to_str().unwrap()]
            )
            .0,
            0
        );
        fs::write(seed_dir.join("base.txt"), "base\n").unwrap();
        assert_eq!(run_cli(&seed_dir, &["add", "base.txt"]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["commit", "-m", "init"]).0, 0);
        assert_eq!(
            run_cli(&seed_dir, &["remote", "add", "origin", &remote_url]).0,
            0
        );
        assert_eq!(run_cli(&seed_dir, &["push", "-u", "origin", "main"]).0, 0);

        assert_eq!(
            run_cli(&seed_dir, &["switch", "-c", "feat/remote-only"]).0,
            0
        );
        fs::write(seed_dir.join("remote.txt"), "remote\n").unwrap();
        assert_eq!(run_cli(&seed_dir, &["add", "remote.txt"]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["commit", "-m", "remote commit"]).0, 0);
        assert_eq!(
            run_cli(&seed_dir, &["push", "-u", "origin", "feat/remote-only"]).0,
            0
        );

        // Clone into `local_dir` (only `main` exists locally; `feat/remote-only` is remote-only)
        let (code, _, err) = run_cli(
            &tmp.path,
            &["clone", &remote_url, local_dir.to_str().unwrap()],
        );
        assert_eq!(code, 0, "clone failed: {err}");

        let c_repo = CString::new(local_dir.to_str().unwrap()).unwrap();
        let wt1_dir = tmp.path.join("wt-remote-only");
        let c_wt1_name = CString::new("wt-remote-only").unwrap();
        let c_wt1_path = CString::new(wt1_dir.to_str().unwrap()).unwrap();
        let c_remote_ref = CString::new("remotes/origin/feat/remote-only").unwrap();

        // 1. Remote branch worktree creation creates local tracking branch and checks it out non-detached
        let (code, _, err) = unsafe {
            unpack_result(vibearbor_git_worktree_add(
                c_repo.as_ptr(),
                c_wt1_name.as_ptr(),
                c_wt1_path.as_ptr(),
                c_remote_ref.as_ptr(),
                0,
            ))
        };
        assert_eq!(code, 0, "remote worktree_add failed: {err}");
        assert!(wt1_dir.join("remote.txt").exists());

        let wt1_repo = git2::Repository::open(&wt1_dir).unwrap();
        assert!(!wt1_repo.head_detached().unwrap());
        assert_eq!(
            wt1_repo.head().unwrap().name().ok(),
            Some("refs/heads/feat/remote-only")
        );

        let local_repo = git2::Repository::open(&local_dir).unwrap();
        let local_branch = local_repo
            .find_branch("feat/remote-only", git2::BranchType::Local)
            .unwrap();
        let upstream = local_branch.upstream().unwrap();
        assert_eq!(upstream.name().unwrap(), Some("origin/feat/remote-only"));

        // 2a. Reject branch already checked out in main repo (`main`)
        let wt_main_dup = tmp.path.join("wt-main-dup");
        let c_wt_main_name = CString::new("wt-main-dup").unwrap();
        let c_wt_main_path = CString::new(wt_main_dup.to_str().unwrap()).unwrap();
        let c_main_branch = CString::new("main").unwrap();
        let (code, _, err) = unsafe {
            unpack_result(vibearbor_git_worktree_add(
                c_repo.as_ptr(),
                c_wt_main_name.as_ptr(),
                c_wt_main_path.as_ptr(),
                c_main_branch.as_ptr(),
                0,
            ))
        };
        assert_ne!(code, 0);
        assert!(
            err.contains("already checked out"),
            "expected already checked out error for main, got: {err}"
        );

        // 2b. Reject branch already checked out in linked worktree (`feat/remote-only`)
        let wt_dup = tmp.path.join("wt-remote-dup");
        let c_wt_dup_name = CString::new("wt-remote-dup").unwrap();
        let c_wt_dup_path = CString::new(wt_dup.to_str().unwrap()).unwrap();
        let c_local_remote_only = CString::new("feat/remote-only").unwrap();
        let (code, _, err) = unsafe {
            unpack_result(vibearbor_git_worktree_add(
                c_repo.as_ptr(),
                c_wt_dup_name.as_ptr(),
                c_wt_dup_path.as_ptr(),
                c_local_remote_only.as_ptr(),
                0,
            ))
        };
        assert_ne!(code, 0);
        assert!(
            err.contains("already checked out"),
            "expected already checked out error for feat/remote-only, got: {err}"
        );

        // 3. Failed `create_branch = 1` (reusing existing worktree name) rolls back and deletes new local branch
        let wt_fail_dir = tmp.path.join("wt-rollback-fail");
        let c_wt_fail_path = CString::new(wt_fail_dir.to_str().unwrap()).unwrap();
        let c_rollback_branch = CString::new("feat/should-rollback").unwrap();
        let (code, _, err) = unsafe {
            unpack_result(vibearbor_git_worktree_add(
                c_repo.as_ptr(),
                c_wt1_name.as_ptr(), // existing worktree name causes main_repo.worktree(...) to fail
                c_wt_fail_path.as_ptr(),
                c_rollback_branch.as_ptr(),
                1,
            ))
        };
        assert_ne!(code, 0, "expected duplicate worktree name to fail: {err}");
        assert!(
            local_repo
                .find_branch("feat/should-rollback", git2::BranchType::Local)
                .is_err(),
            "created branch must be deleted on worktree creation failure"
        );
    }

    fn init_repo_with_files(prefix: &str, files: &[(&str, &str)]) -> (TempDir, PathBuf) {
        let tmp = TempDir::new(prefix);
        let repo = tmp.path.join("repo");
        assert_eq!(
            run_cli(&tmp.path, &["init", "-b", "main", repo.to_str().unwrap()]).0,
            0
        );
        for (rel, content) in files {
            let full = repo.join(rel);
            if let Some(parent) = full.parent() {
                fs::create_dir_all(parent).unwrap();
            }
            fs::write(full, content).unwrap();
        }
        assert_eq!(run_cli(&repo, &["add", "-A"]).0, 0);
        assert_eq!(run_cli(&repo, &["commit", "-m", "initial"]).0, 0);
        (tmp, repo)
    }

    #[test]
    fn test_checkout_dot_from_root_and_subdir_and_deleted_files() {
        let (_tmp, repo) = init_repo_with_files(
            "checkout_dot",
            &[
                ("root.txt", "root-v1\n"),
                ("sub/a.txt", "sub-a-v1\n"),
                ("sub/nested/b.txt", "sub-b-v1\n"),
            ],
        );

        // 1. Modify root + sub, delete sub/nested/b.txt, add untracked file
        fs::write(repo.join("root.txt"), "root-dirty\n").unwrap();
        fs::write(repo.join("sub/a.txt"), "sub-a-dirty\n").unwrap();
        fs::remove_file(repo.join("sub/nested/b.txt")).unwrap();
        fs::write(repo.join("untracked.txt"), "keep-me\n").unwrap();

        // `git checkout .` from subdir discards only files in `sub`
        let sub_dir = repo.join("sub");
        let (code, out, err) = run_cli(&sub_dir, &["checkout", "."]);
        assert_eq!(code, 0, "subdir checkout . failed: {err}");
        assert!(out.contains("Updated 2 path(s) from the index"));
        assert_eq!(fs::read_to_string(repo.join("sub/a.txt")).unwrap(), "sub-a-v1\n");
        assert_eq!(
            fs::read_to_string(repo.join("sub/nested/b.txt")).unwrap(),
            "sub-b-v1\n"
        );
        // Root file untouched by subdir checkout, untracked preserved
        assert_eq!(fs::read_to_string(repo.join("root.txt")).unwrap(), "root-dirty\n");
        assert_eq!(fs::read_to_string(repo.join("untracked.txt")).unwrap(), "keep-me\n");

        // 2. `git checkout .` from root discards root.txt, preserves untracked.txt
        let (code, _, err) = run_cli(&repo, &["checkout", "."]);
        assert_eq!(code, 0, "root checkout . failed: {err}");
        assert_eq!(fs::read_to_string(repo.join("root.txt")).unwrap(), "root-v1\n");
        assert_eq!(fs::read_to_string(repo.join("untracked.txt")).unwrap(), "keep-me\n");

        // 3. `git checkout <file>` on modified and deleted tracked file (from root & subdir)
        fs::write(repo.join("root.txt"), "dirty-again\n").unwrap();
        fs::remove_file(repo.join("sub/a.txt")).unwrap();
        let (code, _, err) = run_cli(&repo, &["checkout", "root.txt"]);
        assert_eq!(code, 0, "checkout root.txt failed: {err}");
        assert_eq!(fs::read_to_string(repo.join("root.txt")).unwrap(), "root-v1\n");

        let (code, _, err) = run_cli(&sub_dir, &["checkout", "a.txt"]);
        assert_eq!(code, 0, "checkout deleted a.txt from subdir failed: {err}");
        assert_eq!(fs::read_to_string(repo.join("sub/a.txt")).unwrap(), "sub-a-v1\n");
    }

    #[test]
    fn test_checkout_pathspecs_brackets_trees_errors_and_branches() {
        let (_tmp, repo) = init_repo_with_files(
            "checkout_paths",
            &[
                ("a.txt", "a-v1\n"),
                ("b.txt", "b-v1\n"),
                ("pages/[id].tsx", "page-v1\n"),
            ],
        );

        let r = git2::Repository::open(&repo).unwrap();
        let c1_oid = r.head().unwrap().peel_to_commit().unwrap().id().to_string();

        fs::write(repo.join("a.txt"), "a-v2\n").unwrap();
        fs::write(repo.join("b.txt"), "b-v2\n").unwrap();
        fs::write(repo.join("pages/[id].tsx"), "page-v2\n").unwrap();
        assert_eq!(run_cli(&repo, &["add", "-A"]).0, 0);
        assert_eq!(run_cli(&repo, &["commit", "-m", "v2"]).0, 0);

        // Dirty all 3 files
        fs::write(repo.join("a.txt"), "a-dirty\n").unwrap();
        fs::write(repo.join("b.txt"), "b-dirty\n").unwrap();
        fs::write(repo.join("pages/[id].tsx"), "page-dirty\n").unwrap();

        // `git checkout -- <file>`, `git checkout a.txt b.txt`, and literal `[id]` path
        let (code, _, err) = run_cli(&repo, &["checkout", "--", "pages/[id].tsx"]);
        assert_eq!(code, 0, "checkout bracket path failed: {err}");
        assert_eq!(
            fs::read_to_string(repo.join("pages/[id].tsx")).unwrap(),
            "page-v2\n"
        );

        let (code, _, err) = run_cli(&repo, &["checkout", "a.txt", "b.txt"]);
        assert_eq!(code, 0, "checkout multiple paths failed: {err}");
        assert_eq!(fs::read_to_string(repo.join("a.txt")).unwrap(), "a-v2\n");
        assert_eq!(fs::read_to_string(repo.join("b.txt")).unwrap(), "b-v2\n");

        // `git checkout <commit> -- <file>` updates BOTH index and worktree
        let (code, out, err) = run_cli(&repo, &["checkout", &c1_oid, "--", "a.txt"]);
        assert_eq!(code, 0, "checkout <commit> -- a.txt failed: {err}");
        assert!(out.contains(&c1_oid[..7]));
        assert_eq!(fs::read_to_string(repo.join("a.txt")).unwrap(), "a-v1\n");
        let (_, status_out, _) = run_cli(&repo, &["status", "--porcelain"]);
        assert!(
            status_out.contains("M  a.txt"),
            "expected a.txt staged in index, got: {status_out}"
        );

        // `git checkout HEAD -- <file>` restores both index and worktree to HEAD
        fs::write(repo.join("a.txt"), "a-dirty-2\n").unwrap();
        let (code, _, err) = run_cli(&repo, &["checkout", "HEAD", "--", "a.txt"]);
        assert_eq!(code, 0, "checkout HEAD -- a.txt failed: {err}");
        assert_eq!(fs::read_to_string(repo.join("a.txt")).unwrap(), "a-v2\n");
        let (_, status_out, _) = run_cli(&repo, &["status", "--porcelain"]);
        assert!(
            !status_out.contains("a.txt"),
            "expected a.txt clean after HEAD -- a.txt, got: {status_out}"
        );

        // Nonexistent and outside-repo pathspecs fail
        let (code, _, err) = run_cli(&repo, &["checkout", "nonexistent.txt"]);
        assert_ne!(code, 0);
        assert!(
            err.contains("did not match any file(s) known to git"),
            "unexpected error: {err}"
        );

        let (code, _, err) = run_cli(&repo, &["checkout", "--", "../outside.txt"]);
        assert_ne!(code, 0);
        assert!(
            err.contains("outside repository"),
            "unexpected outside error: {err}"
        );

        // `git checkout -b new-branch <start-point>` and `git checkout -B existing-branch`
        let (code, _, err) = run_cli(&repo, &["checkout", "-b", "topic", &c1_oid]);
        assert_eq!(code, 0, "checkout -b topic c1 failed: {err}");
        assert_eq!(fs::read_to_string(repo.join("a.txt")).unwrap(), "a-v1\n");

        let (code, _, err) = run_cli(&repo, &["checkout", "-B", "topic", "main"]);
        assert_eq!(code, 0, "checkout -B topic main failed: {err}");
        assert_eq!(fs::read_to_string(repo.join("a.txt")).unwrap(), "a-v2\n");
    }

    #[test]
    fn test_restore_and_reset_pathspecs_including_unborn_head() {
        // 1. Unborn HEAD unstaging via `git restore --staged` and `git reset`
        let tmp_unborn = TempDir::new("unborn_restore_reset");
        let unborn_repo = tmp_unborn.path.join("repo");
        assert_eq!(
            run_cli(
                &tmp_unborn.path,
                &["init", "-b", "main", unborn_repo.to_str().unwrap()]
            )
            .0,
            0
        );
        fs::write(unborn_repo.join("first.txt"), "1\n").unwrap();
        fs::write(unborn_repo.join("second.txt"), "2\n").unwrap();
        assert_eq!(run_cli(&unborn_repo, &["add", "-A"]).0, 0);

        let (code, _, err) = run_cli(&unborn_repo, &["restore", "--staged", "first.txt"]);
        assert_eq!(code, 0, "restore --staged unborn failed: {err}");
        let (_, status_out, _) = run_cli(&unborn_repo, &["status", "--porcelain"]);
        assert!(status_out.contains("?? first.txt"), "got: {status_out}");
        assert!(status_out.contains("A  second.txt"), "got: {status_out}");

        let (code, _, err) = run_cli(&unborn_repo, &["reset", "HEAD", "second.txt"]);
        assert_eq!(code, 0, "reset HEAD <file> unborn failed: {err}");
        let (_, status_out, _) = run_cli(&unborn_repo, &["status", "--porcelain"]);
        assert!(status_out.contains("?? second.txt"), "got: {status_out}");

        // Re-stage and verify `git reset -- <file>` on unborn HEAD
        assert_eq!(run_cli(&unborn_repo, &["add", "first.txt"]).0, 0);
        let (code, _, err) = run_cli(&unborn_repo, &["reset", "--", "first.txt"]);
        assert_eq!(code, 0, "reset -- <file> unborn failed: {err}");
        let (_, status_out, _) = run_cli(&unborn_repo, &["status", "--porcelain"]);
        assert!(status_out.contains("?? first.txt"), "got: {status_out}");

        // 2. Normal repo with multiple commits for restore & reset
        let (_tmp, repo) = init_repo_with_files(
            "restore_reset",
            &[("a.txt", "v1\n"), ("b.txt", "b-v1\n")],
        );
        let r = git2::Repository::open(&repo).unwrap();
        let c1_oid = r.head().unwrap().peel_to_commit().unwrap().id().to_string();

        fs::write(repo.join("a.txt"), "v2\n").unwrap();
        assert_eq!(run_cli(&repo, &["add", "a.txt"]).0, 0);
        assert_eq!(run_cli(&repo, &["commit", "-m", "v2"]).0, 0);

        // `git restore <file>` and `git restore .`
        fs::write(repo.join("a.txt"), "dirty\n").unwrap();
        fs::write(repo.join("b.txt"), "b-dirty\n").unwrap();
        let (code, _, err) = run_cli(&repo, &["restore", "a.txt"]);
        assert_eq!(code, 0, "restore a.txt failed: {err}");
        assert_eq!(fs::read_to_string(repo.join("a.txt")).unwrap(), "v2\n");
        assert_eq!(fs::read_to_string(repo.join("b.txt")).unwrap(), "b-dirty\n");

        let (code, _, err) = run_cli(&repo, &["restore", "."]);
        assert_eq!(code, 0, "restore . failed: {err}");
        assert_eq!(fs::read_to_string(repo.join("b.txt")).unwrap(), "b-v1\n");

        // `git restore --staged <file>` on modified AND newly added staged
        fs::write(repo.join("a.txt"), "v3-staged\n").unwrap();
        fs::write(repo.join("new.txt"), "new\n").unwrap();
        assert_eq!(run_cli(&repo, &["add", "a.txt", "new.txt"]).0, 0);

        let (code, _, err) = run_cli(&repo, &["restore", "--staged", "a.txt"]);
        assert_eq!(code, 0, "restore --staged a.txt failed: {err}");
        assert_eq!(fs::read_to_string(repo.join("a.txt")).unwrap(), "v3-staged\n");
        let (_, status_out, _) = run_cli(&repo, &["status", "--porcelain"]);
        assert!(status_out.contains(" M a.txt"), "got: {status_out}");

        let (code, _, err) = run_cli(&repo, &["restore", "--staged", "new.txt"]);
        assert_eq!(code, 0, "restore --staged new.txt failed: {err}");
        let (_, status_out, _) = run_cli(&repo, &["status", "--porcelain"]);
        assert!(status_out.contains("?? new.txt"), "got: {status_out}");
        fs::remove_file(repo.join("new.txt")).unwrap();

        // `git restore -S -W <file>` discards both staged and worktree changes
        assert_eq!(run_cli(&repo, &["add", "a.txt"]).0, 0);
        fs::write(repo.join("a.txt"), "v4-worktree\n").unwrap();
        let (code, _, err) = run_cli(&repo, &["restore", "-S", "-W", "a.txt"]);
        assert_eq!(code, 0, "restore -S -W a.txt failed: {err}");
        assert_eq!(fs::read_to_string(repo.join("a.txt")).unwrap(), "v2\n");
        let (_, status_out, _) = run_cli(&repo, &["status", "--porcelain"]);
        assert!(status_out.is_empty(), "expected clean repo, got: {status_out}");

        // `git restore --source=<rev> <file>` updates worktree ONLY, leaves index untouched
        fs::write(repo.join("a.txt"), "v2-staged\n").unwrap();
        assert_eq!(run_cli(&repo, &["add", "a.txt"]).0, 0);
        let source_flag = format!("--source={}", c1_oid);
        let (code, _, err) = run_cli(&repo, &["restore", &source_flag, "a.txt"]);
        assert_eq!(code, 0, "restore --source failed: {err}");
        assert_eq!(fs::read_to_string(repo.join("a.txt")).unwrap(), "v1\n");
        let (_, status_out, _) = run_cli(&repo, &["status", "--porcelain"]);
        assert!(
            status_out.contains("MM a.txt"),
            "expected staged v2-staged vs HEAD and worktree v1 vs index (MM), got: {status_out}"
        );

        // `git reset HEAD <file>` and `git reset -- <file>`
        let (code, _, err) = run_cli(&repo, &["reset", "HEAD", "a.txt"]);
        assert_eq!(code, 0, "reset HEAD a.txt failed: {err}");
        let (_, status_out, _) = run_cli(&repo, &["status", "--porcelain"]);
        assert!(status_out.contains(" M a.txt"), "got: {status_out}");

        assert_eq!(run_cli(&repo, &["add", "a.txt"]).0, 0);
        let (code, _, err) = run_cli(&repo, &["reset", "--", "a.txt"]);
        assert_eq!(code, 0, "reset -- a.txt failed: {err}");
        let (_, status_out, _) = run_cli(&repo, &["status", "--porcelain"]);
        assert!(status_out.contains(" M a.txt"), "got: {status_out}");

        // `--soft` / `--hard` with pathspecs must fail
        let (code, _, err) = run_cli(&repo, &["reset", "--hard", "--", "a.txt"]);
        assert_ne!(code, 0);
        assert!(err.contains("Cannot do soft/hard reset with paths."));
    }

    #[test]
    fn test_checkout_force_create_on_current_head_keeps_symbolic_branch() {
        let (_tmp, repo) = init_repo_with_files("checkout_B_head", &[("f.txt", "c1\n")]);
        let r = git2::Repository::open(&repo).unwrap();
        let c1_oid = r.head().unwrap().peel_to_commit().unwrap().id();

        fs::write(repo.join("f.txt"), "c2\n").unwrap();
        assert_eq!(run_cli(&repo, &["add", "f.txt"]).0, 0);
        assert_eq!(run_cli(&repo, &["commit", "-m", "c2"]).0, 0);
        let c2_oid = r.head().unwrap().peel_to_commit().unwrap().id();

        // Failing `-B` due to dirty conflict without `-f` must leave HEAD symbolic on `main` at c2
        fs::write(repo.join("f.txt"), "dirty\n").unwrap();
        let (code, _, _err) = run_cli(&repo, &["checkout", "-B", "main", &c1_oid.to_string()]);
        assert_ne!(code, 0);
        assert!(!r.head_detached().unwrap());
        assert_eq!(r.head().unwrap().name().ok(), Some("refs/heads/main"));
        assert_eq!(r.head().unwrap().peel_to_commit().unwrap().id(), c2_oid);

        // Clean working tree + `switch -C main <c1>` resets current branch while staying symbolic
        assert_eq!(run_cli(&repo, &["checkout", "--", "f.txt"]).0, 0);
        let (code, _, err) = run_cli(&repo, &["switch", "-C", "main", &c1_oid.to_string()]);
        assert_eq!(code, 0, "switch -C main c1 failed: {err}");
        assert!(!r.head_detached().unwrap());
        assert_eq!(r.head().unwrap().name().ok(), Some("refs/heads/main"));
        assert_eq!(r.head().unwrap().peel_to_commit().unwrap().id(), c1_oid);
        assert_eq!(fs::read_to_string(repo.join("f.txt")).unwrap(), "c1\n");
    }

    #[test]
    fn test_restore_staged_and_worktree_absent_from_head_leaves_index_untouched() {
        let (_tmp, repo) = init_repo_with_files("restore_sw_atomic", &[("tracked.txt", "v1\n")]);

        fs::write(repo.join("added.txt"), "staged-new\n").unwrap();
        assert_eq!(run_cli(&repo, &["add", "added.txt"]).0, 0);

        let (code, _, err) = run_cli(&repo, &["restore", "-S", "-W", "added.txt"]);
        assert_ne!(code, 0);
        assert!(
            err.contains("did not match any file(s) known to git"),
            "unexpected error: {err}"
        );

        // Index must still contain `added.txt` as staged (`A  added.txt`)
        let (_, status_out, _) = run_cli(&repo, &["status", "--porcelain"]);
        assert!(
            status_out.contains("A  added.txt"),
            "expected added.txt to remain staged in index, got: {status_out}"
        );
    }

    #[cfg(unix)]
    #[test]
    fn test_checkout_tracked_symlink_pointing_outside_repo() {
        use std::os::unix::fs::symlink;

        let tmp = TempDir::new("checkout_symlink");
        let outside = tmp.path.join("outside_target.txt");
        fs::write(&outside, "outside\n").unwrap();

        let repo = tmp.path.join("repo");
        assert_eq!(
            run_cli(&tmp.path, &["init", "-b", "main", repo.to_str().unwrap()]).0,
            0
        );
        let link_path = repo.join("ext_link");
        symlink(&outside, &link_path).unwrap();
        assert_eq!(run_cli(&repo, &["add", "ext_link"]).0, 0);
        assert_eq!(run_cli(&repo, &["commit", "-m", "add symlink"]).0, 0);

        // Replace symlink in working tree with a regular file (or broken/changed link)
        fs::remove_file(&link_path).unwrap();
        fs::write(&link_path, "replaced\n").unwrap();

        // Point symlink back to outside via another link to test symlink preservation too
        let (code, _, err) = run_cli(&repo, &["checkout", "--", "ext_link"]);
        assert_eq!(code, 0, "checkout -- ext_link (regular file) failed: {err}");
        let meta = fs::symlink_metadata(&link_path).unwrap();
        assert!(meta.file_type().is_symlink());
        assert_eq!(fs::read_link(&link_path).unwrap(), outside);

        // Now modify the symlink itself so it still exists as a symlink pointing elsewhere outside
        let other_outside = tmp.path.join("other_outside.txt");
        fs::remove_file(&link_path).unwrap();
        symlink(&other_outside, &link_path).unwrap();

        let (code, _, err) = run_cli(&repo, &["checkout", "--", "ext_link"]);
        assert_eq!(code, 0, "checkout -- ext_link (symlink) failed: {err}");
        assert_eq!(fs::read_link(&link_path).unwrap(), outside);
    }

    #[test]
    fn test_log_revisions_ranges_formats_and_ambiguous_errors() {
        let tmp = TempDir::new("log_revisions");
        let bare_dir = tmp.path.join("remote.git");
        let seed_dir = tmp.path.join("seed");
        let local_dir = tmp.path.join("local");

        assert_eq!(
            run_cli(
                &tmp.path,
                &["init", "--bare", "-b", "main", bare_dir.to_str().unwrap()]
            )
            .0,
            0
        );
        let remote_url = format!("file://{}", bare_dir.display());

        // Seed 3 commits (c1, c2, c3)
        assert_eq!(
            run_cli(
                &tmp.path,
                &["init", "-b", "main", seed_dir.to_str().unwrap()]
            )
            .0,
            0
        );
        fs::write(seed_dir.join("a.txt"), "a1\n").unwrap();
        assert_eq!(run_cli(&seed_dir, &["add", "a.txt"]).0, 0);
        assert_eq!(
            run_cli(
                &seed_dir,
                &["-c", "user.name=Alice", "-c", "user.email=alice@example.com", "commit", "-m", "c1 commit"]
            )
            .0,
            0
        );

        fs::write(seed_dir.join("b.txt"), "b1\n").unwrap();
        assert_eq!(run_cli(&seed_dir, &["add", "b.txt"]).0, 0);
        assert_eq!(
            run_cli(
                &seed_dir,
                &["-c", "user.name=Bob", "-c", "user.email=bob@example.com", "commit", "-m", "c2 commit"]
            )
            .0,
            0
        );

        fs::write(seed_dir.join("a.txt"), "a2\n").unwrap();
        assert_eq!(run_cli(&seed_dir, &["add", "a.txt"]).0, 0);
        assert_eq!(
            run_cli(
                &seed_dir,
                &["-c", "user.name=Carol", "-c", "user.email=carol@example.com", "commit", "-m", "c3 commit"]
            )
            .0,
            0
        );

        assert_eq!(
            run_cli(&seed_dir, &["remote", "add", "origin", &remote_url]).0,
            0
        );
        assert_eq!(run_cli(&seed_dir, &["push", "-u", "origin", "main"]).0, 0);

        // Clone into local_dir
        assert_eq!(
            run_cli(&tmp.path, &["clone", &remote_url, local_dir.to_str().unwrap()]).0,
            0
        );

        // Record c1, c2, c3 hashes
        let (_, c1_hash, _) = run_cli(&local_dir, &["rev-parse", "HEAD~2"]);
        let c1_hash = c1_hash.trim().to_string();
        let (_, c2_hash, _) = run_cli(&local_dir, &["rev-parse", "HEAD~1"]);
        let c2_hash = c2_hash.trim().to_string();
        let (_, c3_hash, _) = run_cli(&local_dir, &["rev-parse", "HEAD"]);
        let c3_hash = c3_hash.trim().to_string();

        // Advance seed + bare remote with c4, c5 and fetch in local_dir so origin/main is ahead of local main
        fs::write(seed_dir.join("c.txt"), "c4\n").unwrap();
        assert_eq!(run_cli(&seed_dir, &["add", "c.txt"]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["commit", "-m", "c4 remote"]).0, 0);
        fs::write(seed_dir.join("c.txt"), "c5\n").unwrap();
        assert_eq!(run_cli(&seed_dir, &["add", "c.txt"]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["commit", "-m", "c5 remote"]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["push", "origin", "main"]).0, 0);
        assert_eq!(run_cli(&local_dir, &["fetch", "origin"]).0, 0);

        // 1. `git log -1 <c1_hash>` returns ONLY c1 (NOT HEAD/c3)
        let (code, out, err) = run_cli(&local_dir, &["log", "-1", &c1_hash[..7]]);
        assert_eq!(code, 0, "log -1 c1 failed: {err}");
        assert!(out.contains(&c1_hash), "expected c1 hash in: {out}");
        assert!(out.contains("c1 commit"));
        assert!(out.contains("Date:"), "expected Date header in: {out}");
        assert!(!out.contains("c3 commit"), "must NOT return HEAD/c3: {out}");

        // 2. `git log -1 origin/main` returns origin/main's tip (c5), NOT local main (c3)
        let (code, out, err) = run_cli(&local_dir, &["log", "-1", "origin/main"]);
        assert_eq!(code, 0, "log -1 origin/main failed: {err}");
        assert!(out.contains("c5 remote"), "expected c5 remote, got: {out}");
        assert!(!out.contains("c3 commit"));

        // 3. `git log main..origin/main --oneline` returns ONLY commits on origin/main not in main (c4, c5)
        let (code, out, err) = run_cli(&local_dir, &["log", "main..origin/main", "--oneline"]);
        assert_eq!(code, 0, "log main..origin/main failed: {err}");
        let lines: Vec<&str> = out.lines().collect();
        assert_eq!(lines.len(), 2, "expected 2 commits, got: {out}");
        assert!(out.contains("c4 remote"));
        assert!(out.contains("c5 remote"));
        assert!(!out.contains("c3 commit"));

        // 4. Unknown revision fails non-zero (NEVER returns HEAD)
        let (code, out, err) = run_cli(&local_dir, &["log", "-1", "deadbeefdeadbeef"]);
        assert_ne!(code, 0);
        assert!(out.is_empty());
        assert!(
            err.contains("ambiguous argument") && err.contains("deadbeefdeadbeef"),
            "expected ambiguous argument error, got: {err}"
        );

        // 5. `--format=%H%x1f%h%x1f%an%x1f%aI%x1f%s -n 2` outputs exact \x1f-delimited fields + ISO-8601 date
        let (code, out, err) = run_cli(
            &local_dir,
            &["log", "--format=%H%x1f%h%x1f%an%x1f%aI%x1f%s", "-n", "2"],
        );
        assert_eq!(code, 0, "log --format failed: {err}");
        let fmt_lines: Vec<&str> = out.lines().collect();
        assert_eq!(fmt_lines.len(), 2);
        let fields: Vec<&str> = fmt_lines[0].split('\x1f').collect();
        assert_eq!(fields.len(), 5, "expected 5 fields, got: {:?}", fields);
        assert_eq!(fields[0], c3_hash);
        assert_eq!(fields[1], &c3_hash[..7]);
        assert_eq!(fields[2], "Carol");
        assert!(fields[3].contains('T'), "expected ISO-8601 date, got: {}", fields[3]);
        assert_eq!(fields[4], "c3 commit");

        // 6. `git log -- <file>` filters commits touching `<file>` (a.txt touched by c1 & c3, NOT c2)
        let (code, out, err) = run_cli(&local_dir, &["log", "--oneline", "--", "a.txt"]);
        assert_eq!(code, 0, "log -- a.txt failed: {err}");
        assert!(out.contains(&c3_hash[..7]));
        assert!(out.contains(&c1_hash[..7]));
        assert!(!out.contains(&c2_hash[..7]));

        // 7. Extra log filters: --reverse, --skip, --author, --grep, --decorate
        let (code, out, _) = run_cli(
            &local_dir,
            &["log", "--oneline", "--reverse", "--author=Bob"],
        );
        assert_eq!(code, 0);
        assert_eq!(out.lines().count(), 1);
        assert!(out.contains("c2 commit"));

        let (code, out, _) = run_cli(
            &local_dir,
            &["log", "--oneline", "--skip=1", "-n", "1", "--grep=commit"],
        );
        assert_eq!(code, 0);
        assert!(out.contains("c2 commit"));
    }

    #[test]
    fn test_pull_updates_remote_tracking_ref_ff_only_and_rebase_error() {
        let tmp = TempDir::new("pull_tracking");
        let bare_dir = tmp.path.join("remote.git");
        let seed_dir = tmp.path.join("seed");
        let local_dir = tmp.path.join("local");

        assert_eq!(
            run_cli(
                &tmp.path,
                &["init", "--bare", "-b", "main", bare_dir.to_str().unwrap()]
            )
            .0,
            0
        );
        let remote_url = format!("file://{}", bare_dir.display());

        assert_eq!(
            run_cli(&tmp.path, &["init", "-b", "main", seed_dir.to_str().unwrap()]).0,
            0
        );
        fs::write(seed_dir.join("f.txt"), "v1\n").unwrap();
        assert_eq!(run_cli(&seed_dir, &["add", "f.txt"]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["commit", "-m", "v1"]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["remote", "add", "origin", &remote_url]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["push", "-u", "origin", "main"]).0, 0);

        assert_eq!(
            run_cli(&tmp.path, &["clone", &remote_url, local_dir.to_str().unwrap()]).0,
            0
        );

        // Push v2 from seed
        fs::write(seed_dir.join("f.txt"), "v2\n").unwrap();
        assert_eq!(run_cli(&seed_dir, &["add", "f.txt"]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["commit", "-m", "v2"]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["push", "origin", "main"]).0, 0);

        // `git pull` must update BOTH HEAD AND refs/remotes/origin/main
        let (code, _, err) = run_cli(&local_dir, &["pull", "origin", "main"]);
        assert_eq!(code, 0, "pull failed: {err}");
        let (_, head_oid, _) = run_cli(&local_dir, &["rev-parse", "HEAD"]);
        let (_, origin_oid, _) = run_cli(&local_dir, &["rev-parse", "refs/remotes/origin/main"]);
        assert_eq!(head_oid.trim(), origin_oid.trim());

        // `git pull --rebase` up-to-date case
        let (code, out, err) = run_cli(&local_dir, &["pull", "--rebase", "origin", "main"]);
        assert_eq!(code, 0, "pull --rebase up-to-date failed: {err}");
        assert!(out.contains("up to date"), "got: {out}");

        // Push v3 and test `git pull --rebase` fast-forward case
        fs::write(seed_dir.join("f.txt"), "v3\n").unwrap();
        assert_eq!(run_cli(&seed_dir, &["add", "f.txt"]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["commit", "-m", "v3"]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["push", "origin", "main"]).0, 0);

        let (code, out, err) = run_cli(&local_dir, &["pull", "--rebase", "origin", "main"]);
        assert_eq!(code, 0, "pull --rebase ff failed: {err}");
        assert!(out.contains("Fast-forwarded"), "got: {out}");
        assert_eq!(fs::read_to_string(local_dir.join("f.txt")).unwrap(), "v3\n");

        // Create divergence: local commit + remote commit
        fs::write(local_dir.join("local.txt"), "local\n").unwrap();
        assert_eq!(run_cli(&local_dir, &["add", "local.txt"]).0, 0);
        assert_eq!(run_cli(&local_dir, &["commit", "-m", "local diverged"]).0, 0);

        fs::write(seed_dir.join("remote.txt"), "remote\n").unwrap();
        assert_eq!(run_cli(&seed_dir, &["add", "remote.txt"]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["commit", "-m", "remote diverged"]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["push", "origin", "main"]).0, 0);

        // `--ff-only` rejects diverged branches cleanly
        let (code, _, err) = run_cli(&local_dir, &["pull", "--ff-only", "origin", "main"]);
        assert_ne!(code, 0);
        assert!(err.contains("Not possible to fast-forward"), "got: {err}");

        // `--rebase=interactive` returns explicit unsupported error
        let (code, _, err) = run_cli(
            &local_dir,
            &["pull", "--rebase=interactive", "origin", "main"],
        );
        assert_ne!(code, 0);
        assert!(err.contains("--rebase=interactive"), "got: {err}");

        // `--rebase=bogus` returns invalid value error
        let (code, _, err) = run_cli(&local_dir, &["pull", "--rebase=bogus", "origin", "main"]);
        assert_ne!(code, 0);
        assert!(err.contains("invalid value 'bogus'"), "got: {err}");

        // `--rebase --no-ff` returns explicit error
        let (code, _, err) = run_cli(
            &local_dir,
            &["pull", "--rebase", "--no-ff", "origin", "main"],
        );
        assert_ne!(code, 0);
        assert!(err.contains("cannot combine '--rebase' and '--no-ff'"), "got: {err}");

        // Dirty working tree rejection without `--autostash`
        fs::write(local_dir.join("f.txt"), "v3-dirty\n").unwrap();
        let (code, _, err) = run_cli(&local_dir, &["pull", "--rebase", "origin", "main"]);
        assert_ne!(code, 0);
        assert!(err.contains("unstaged or uncommitted changes"), "got: {err}");

        // `--rebase --autostash` rebases linearly and preserves dirty working tree edits
        let (code, out, err) = run_cli(
            &local_dir,
            &["pull", "--rebase", "--autostash", "origin", "main"],
        );
        assert_eq!(code, 0, "pull --rebase --autostash failed: {err}");
        assert!(out.contains("Successfully rebased"), "got: {out}");
        assert_eq!(
            fs::read_to_string(local_dir.join("f.txt")).unwrap(),
            "v3-dirty\n"
        );
        assert_eq!(
            fs::read_to_string(local_dir.join("remote.txt")).unwrap(),
            "remote\n"
        );
        assert_eq!(
            fs::read_to_string(local_dir.join("local.txt")).unwrap(),
            "local\n"
        );
        let (_, merges_out, _) = run_cli(&local_dir, &["rev-list", "--merges", "HEAD"]);
        assert!(merges_out.trim().is_empty(), "expected linear history");
        // Restore clean f.txt for subsequent checks
        fs::write(local_dir.join("f.txt"), "v3\n").unwrap();
        assert_eq!(run_cli(&local_dir, &["push", "origin", "main"]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["pull", "origin", "main"]).0, 0);

        // `pull.rebase=true` config + `--no-rebase` override + `--ff-only` with `pull.rebase=true`
        assert_eq!(
            run_cli(&local_dir, &["config", "pull.rebase", "true"]).0,
            0
        );
        fs::write(local_dir.join("local2.txt"), "l2\n").unwrap();
        assert_eq!(run_cli(&local_dir, &["add", "local2.txt"]).0, 0);
        assert_eq!(run_cli(&local_dir, &["commit", "-m", "local2"]).0, 0);

        fs::write(seed_dir.join("remote2.txt"), "r2\n").unwrap();
        assert_eq!(run_cli(&seed_dir, &["add", "remote2.txt"]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["commit", "-m", "remote2"]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["push", "origin", "main"]).0, 0);

        // `--ff-only` with `pull.rebase=true` on diverged branch must abort cleanly
        let (code, _, err) = run_cli(&local_dir, &["pull", "--ff-only", "origin", "main"]);
        assert_ne!(code, 0);
        assert!(err.contains("Not possible to fast-forward"), "got: {err}");

        // `--no-rebase` overrides `pull.rebase=true` and creates a merge commit
        let (code, _, err) = run_cli(&local_dir, &["pull", "--no-rebase", "origin", "main"]);
        assert_eq!(code, 0, "pull --no-rebase failed: {err}");
        let (_, merges_out, _) = run_cli(&local_dir, &["rev-list", "--merges", "HEAD"]);
        assert!(!merges_out.trim().is_empty(), "expected merge commit");

        // `pull` using `pull.rebase=true` without flags + `rebase.autostash=true` & `--no-autostash`
        assert_eq!(run_cli(&local_dir, &["push", "origin", "main"]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["pull", "origin", "main"]).0, 0);
        fs::write(local_dir.join("local3.txt"), "l3\n").unwrap();
        assert_eq!(run_cli(&local_dir, &["add", "local3.txt"]).0, 0);
        assert_eq!(run_cli(&local_dir, &["commit", "-m", "local3"]).0, 0);

        fs::write(seed_dir.join("remote3.txt"), "r3\n").unwrap();
        assert_eq!(run_cli(&seed_dir, &["add", "remote3.txt"]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["commit", "-m", "remote3"]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["push", "origin", "main"]).0, 0);
        let (_, remote3_oid, _) = run_cli(&seed_dir, &["rev-parse", "HEAD"]);

        assert_eq!(
            run_cli(&local_dir, &["config", "rebase.autostash", "true"]).0,
            0
        );
        fs::write(local_dir.join("f.txt"), "v3-cfg-autostash\n").unwrap();
        // `--no-autostash` overrides `rebase.autostash=true`
        let (code, _, err) = run_cli(&local_dir, &["pull", "--no-autostash", "origin", "main"]);
        assert_ne!(code, 0);
        assert!(err.contains("unstaged or uncommitted changes"), "got: {err}");

        // Without `--no-autostash`, `rebase.autostash=true` succeeds
        let (code, out, err) = run_cli(&local_dir, &["pull", "origin", "main"]);
        assert_eq!(code, 0, "pull with pull.rebase=true + rebase.autostash=true failed: {err}");
        assert!(out.contains("Successfully rebased"), "got: {out}");
        assert_eq!(
            fs::read_to_string(local_dir.join("f.txt")).unwrap(),
            "v3-cfg-autostash\n"
        );
        let (_, parent_oid, _) = run_cli(&local_dir, &["rev-parse", "HEAD~1"]);
        assert_eq!(parent_oid.trim(), remote3_oid.trim());
        fs::write(local_dir.join("f.txt"), "v3\n").unwrap();
        assert_eq!(run_cli(&local_dir, &["push", "origin", "main"]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["pull", "origin", "main"]).0, 0);

        // `branch.main.rebase=false` overrides `pull.rebase=true`; CLI `--rebase=yes` / `--rebase=merges` override branch config
        assert_eq!(
            run_cli(&local_dir, &["config", "branch.main.rebase", "false"]).0,
            0
        );
        fs::write(local_dir.join("local4.txt"), "l4\n").unwrap();
        assert_eq!(run_cli(&local_dir, &["add", "local4.txt"]).0, 0);
        assert_eq!(run_cli(&local_dir, &["commit", "-m", "local4"]).0, 0);
        fs::write(seed_dir.join("remote4.txt"), "r4\n").unwrap();
        assert_eq!(run_cli(&seed_dir, &["add", "remote4.txt"]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["commit", "-m", "remote4"]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["push", "origin", "main"]).0, 0);

        // `branch.main.rebase=false` wins over `pull.rebase=true` -> merge commit
        let (_, before_merge_oid, _) = run_cli(&local_dir, &["rev-parse", "HEAD"]);
        let (code, out, err) = run_cli(&local_dir, &["pull", "origin", "main"]);
        assert_eq!(code, 0, "pull with branch.main.rebase=false failed: {err}");
        assert!(out.contains("Merge made"), "got: {out}");

        // Reset back before merge and test `--rebase=merges` overriding `branch.main.rebase=false`
        assert_eq!(
            run_cli(&local_dir, &["reset", "--hard", before_merge_oid.trim()]).0,
            0
        );
        let (_, remote4_oid, _) = run_cli(&seed_dir, &["rev-parse", "HEAD"]);
        let (code, out, err) = run_cli(
            &local_dir,
            &["pull", "--rebase=merges", "origin", "main"],
        );
        assert_eq!(code, 0, "pull --rebase=merges failed: {err}");
        assert!(out.contains("Successfully rebased"), "got: {out}");
        let (_, parent_oid, _) = run_cli(&local_dir, &["rev-parse", "HEAD~1"]);
        assert_eq!(parent_oid.trim(), remote4_oid.trim());

        // `--rebase=yes` and `--rebase=false` parsing on up-to-date repo
        let (code, out, err) = run_cli(&local_dir, &["pull", "--rebase=yes", "origin", "main"]);
        assert_eq!(code, 0, "pull --rebase=yes failed: {err}");
        assert!(out.contains("up to date"), "got: {out}");
        let (code, out, err) = run_cli(&local_dir, &["pull", "--rebase=false", "origin", "main"]);
        assert_eq!(code, 0, "pull --rebase=false failed: {err}");
        assert!(out.contains("Already up to date"), "got: {out}");

        // `pull` rejected when repo.state() != Clean without mutating FETCH_HEAD
        assert_eq!(run_cli(&local_dir, &["push", "origin", "main"]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["pull", "origin", "main"]).0, 0);
        fs::write(seed_dir.join("remote5.txt"), "r5\n").unwrap();
        assert_eq!(run_cli(&seed_dir, &["add", "remote5.txt"]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["commit", "-m", "remote5"]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["push", "origin", "main"]).0, 0);
        let (_, remote5_oid, _) = run_cli(&seed_dir, &["rev-parse", "HEAD"]);

        let fetch_head_before = fs::read_to_string(local_dir.join(".git/FETCH_HEAD")).unwrap();
        // Put local_dir into merge conflict state
        assert_eq!(run_cli(&local_dir, &["checkout", "-b", "side"]).0, 0);
        fs::write(local_dir.join("f.txt"), "side\n").unwrap();
        assert_eq!(run_cli(&local_dir, &["add", "f.txt"]).0, 0);
        assert_eq!(run_cli(&local_dir, &["commit", "-m", "side"]).0, 0);
        assert_eq!(run_cli(&local_dir, &["checkout", "main"]).0, 0);
        fs::write(local_dir.join("f.txt"), "main-edit\n").unwrap();
        assert_eq!(run_cli(&local_dir, &["add", "f.txt"]).0, 0);
        assert_eq!(run_cli(&local_dir, &["commit", "-m", "main-edit"]).0, 0);
        let (code, _, _) = run_cli(&local_dir, &["merge", "side"]);
        assert_ne!(code, 0);

        let (code, _, err) = run_cli(&local_dir, &["pull", "--rebase", "origin", "main"]);
        assert_ne!(code, 0);
        assert!(err.contains("not in a clean state"), "got: {err}");
        let fetch_head_after = fs::read_to_string(local_dir.join(".git/FETCH_HEAD")).unwrap();
        assert_eq!(fetch_head_before, fetch_head_after);
        let (_, origin_ref_after, _) = run_cli(&local_dir, &["rev-parse", "refs/remotes/origin/main"]);
        assert_ne!(origin_ref_after.trim(), remote5_oid.trim());
    }

    #[test]
    fn test_show_diff_diff_tree_and_no_index() {
        let (_tmp, repo) = init_repo_with_files(
            "show_diff",
            &[("a.txt", "line1\n"), ("no_nl.txt", "raw_no_newline")],
        );
        let (_, c1, _) = run_cli(&repo, &["rev-parse", "HEAD"]);
        let c1 = c1.trim().to_string();

        fs::write(repo.join("a.txt"), "line1\nline2\n").unwrap();
        fs::write(repo.join("b.txt"), "brand new\n").unwrap();
        assert_eq!(run_cli(&repo, &["add", "-A"]).0, 0);
        assert_eq!(run_cli(&repo, &["commit", "-m", "c2"]).0, 0);
        let (_, c2, _) = run_cli(&repo, &["rev-parse", "HEAD"]);
        let c2 = c2.trim().to_string();

        // Branch off c1 for three-dot merge-base diff
        assert_eq!(run_cli(&repo, &["checkout", "-b", "topic", &c1]).0, 0);
        fs::write(repo.join("topic.txt"), "topic\n").unwrap();
        assert_eq!(run_cli(&repo, &["add", "topic.txt"]).0, 0);
        assert_eq!(run_cli(&repo, &["commit", "-m", "topic c3"]).0, 0);
        assert_eq!(run_cli(&repo, &["checkout", "main"]).0, 0);

        // `git show <hash>`
        let (code, out, err) = run_cli(&repo, &["show", &c2]);
        assert_eq!(code, 0, "show failed: {err}");
        assert!(out.contains(&c2));
        assert!(out.contains("+line2"));

        // `git show --no-patch --format=...`
        let (code, out, err) = run_cli(
            &repo,
            &["show", "--no-patch", "--format=%H%x1f%s", &c1],
        );
        assert_eq!(code, 0, "show --no-patch failed: {err}");
        assert_eq!(out.trim(), format!("{}\x1finitial", c1));
        assert!(!out.contains("diff --git"));

        // `git show --stat`
        let (code, out, _) = run_cli(&repo, &["show", "--stat", &c2]);
        assert_eq!(code, 0);
        assert!(out.contains("a.txt"));
        assert!(out.contains("b.txt"));

        // `git show <hash>:<file>` exact bytes with NO extra trailing newline
        let (code, out, err) = run_cli(&repo, &["show", &format!("{}:no_nl.txt", c1)]);
        assert_eq!(code, 0, "show blob failed: {err}");
        assert_eq!(out, "raw_no_newline");

        // `git diff <c1> <c2>`, `<c1>..<c2>`, `topic...main`
        let (code, out1, _) = run_cli(&repo, &["diff", &c1, &c2]);
        assert_eq!(code, 0);
        assert!(out1.contains("+line2"));
        let (code, out2, _) = run_cli(&repo, &["diff", &format!("{}..{}", c1, c2)]);
        assert_eq!(code, 0);
        assert_eq!(out1, out2);

        let (code, out3, _) = run_cli(&repo, &["diff", "--name-only", "topic...main"]);
        assert_eq!(code, 0);
        assert!(out3.contains("a.txt"));
        assert!(out3.contains("b.txt"));
        assert!(!out3.contains("topic.txt"));

        // `--name-status` & `--numstat`
        let (code, ns, _) = run_cli(&repo, &["diff", "--name-status", &c1, &c2]);
        assert_eq!(code, 0);
        assert!(ns.contains("M\ta.txt"));
        assert!(ns.contains("A\tb.txt"));

        let (code, numstat, _) = run_cli(&repo, &["diff", "--numstat", &c1, &c2]);
        assert_eq!(code, 0);
        assert!(numstat.contains("1\t0\ta.txt"));
        assert!(numstat.contains("1\t0\tb.txt"));

        // `git diff --no-index -- a.txt b.txt`
        let left = repo.join("no_idx_a.txt");
        let right = repo.join("no_idx_b.txt");
        fs::write(&left, "alpha\n").unwrap();
        fs::write(&right, "beta\n").unwrap();
        let (code, diff_out, err_out) = run_cli(
            &repo,
            &["diff", "--no-index", "--", "no_idx_a.txt", "no_idx_b.txt"],
        );
        assert_eq!(code, 1, "expected exit 1 on differing --no-index files");
        assert!(err_out.is_empty());
        assert!(diff_out.contains("-alpha"));
        assert!(diff_out.contains("+beta"));

        fs::write(&right, "alpha\n").unwrap();
        let (code, diff_out, _) = run_cli(
            &repo,
            &["diff", "--no-index", "--", "no_idx_a.txt", "no_idx_b.txt"],
        );
        assert_eq!(code, 0);
        assert!(diff_out.is_empty());

        // `git diff-tree -p <c1> <c2>`
        let (code, dt_out, err) = run_cli(&repo, &["diff-tree", "-p", &c1, &c2]);
        assert_eq!(code, 0, "diff-tree failed: {err}");
        assert!(dt_out.contains("+line2"));
        assert!(dt_out.contains("+brand new"));
    }

    #[test]
    fn test_plumbing_rev_list_merge_base_cat_file_ls_config_and_trees() {
        let (_tmp, repo) = init_repo_with_files(
            "plumbing",
            &[("dir/file.txt", "hello"), ("root.txt", "root\n")],
        );
        let (_, c1, _) = run_cli(&repo, &["rev-parse", "HEAD"]);
        let c1 = c1.trim().to_string();

        // c2 on main
        fs::write(repo.join("root.txt"), "root2\n").unwrap();
        assert_eq!(run_cli(&repo, &["add", "root.txt"]).0, 0);
        assert_eq!(run_cli(&repo, &["commit", "-m", "main c2"]).0, 0);
        let (_, c2, _) = run_cli(&repo, &["rev-parse", "HEAD"]);
        let c2 = c2.trim().to_string();

        // branch feat at c1 with 2 commits
        assert_eq!(run_cli(&repo, &["checkout", "-b", "feat", &c1]).0, 0);
        fs::write(repo.join("feat.txt"), "f1\n").unwrap();
        assert_eq!(run_cli(&repo, &["add", "feat.txt"]).0, 0);
        assert_eq!(run_cli(&repo, &["commit", "-m", "feat 1"]).0, 0);
        fs::write(repo.join("dir/file.txt"), "hello2").unwrap();
        assert_eq!(run_cli(&repo, &["add", "dir/file.txt"]).0, 0);
        assert_eq!(run_cli(&repo, &["commit", "-m", "feat 2"]).0, 0);

        // `rev-list --count A..B` and `--left-right --count A...B`
        let (code, cnt, _) = run_cli(&repo, &["rev-list", "--count", "main..feat"]);
        assert_eq!(code, 0);
        assert_eq!(cnt.trim(), "2");

        let (code, lr, _) = run_cli(&repo, &["rev-list", "--left-right", "--count", "main...feat"]);
        assert_eq!(code, 0);
        assert_eq!(lr.trim(), "1\t2");

        // `rev-list -n 2 HEAD -- dir/file.txt`
        let (code, touching, _) = run_cli(&repo, &["rev-list", "-n", "2", "HEAD", "--", "dir/file.txt"]);
        assert_eq!(code, 0);
        assert_eq!(touching.lines().count(), 2);

        // `merge-base` & `--is-ancestor`
        let (code, mb, _) = run_cli(&repo, &["merge-base", "main", "feat"]);
        assert_eq!(code, 0);
        assert_eq!(mb.trim(), c1);

        let (code, out, err) = run_cli(&repo, &["merge-base", "--is-ancestor", &c1, "feat"]);
        assert_eq!(code, 0);
        assert!(out.is_empty() && err.is_empty());

        let (code, out, err) = run_cli(&repo, &["merge-base", "--is-ancestor", &c2, "feat"]);
        assert_eq!(code, 1);
        assert!(out.is_empty() && err.is_empty());

        // `cat-file`
        let (code, _, err) = run_cli(&repo, &["cat-file", "-e", "HEAD:dir/file.txt"]);
        assert_eq!(code, 0);
        assert!(err.is_empty());

        let (code, out, err) = run_cli(&repo, &["cat-file", "-e", "HEAD:missing.txt"]);
        assert_eq!(code, 1);
        assert!(out.is_empty() && err.is_empty());

        let (code, typ, _) = run_cli(&repo, &["cat-file", "-t", "HEAD:dir/file.txt"]);
        assert_eq!(code, 0);
        assert_eq!(typ.trim(), "blob");

        let (code, sz, _) = run_cli(&repo, &["cat-file", "-s", "HEAD:dir/file.txt"]);
        assert_eq!(code, 0);
        assert_eq!(sz.trim(), "6");

        let (code, blob_raw, _) = run_cli(&repo, &["cat-file", "-p", "HEAD:dir/file.txt"]);
        assert_eq!(code, 0);
        assert_eq!(blob_raw, "hello2");

        let (code, tree_raw, _) = run_cli(&repo, &["cat-file", "-p", "HEAD^{tree}"]);
        assert_eq!(code, 0);
        assert!(tree_raw.contains("tree ") && tree_raw.contains("dir"));

        let (code, commit_raw, _) = run_cli(&repo, &["cat-file", "-p", "HEAD"]);
        assert_eq!(code, 0);
        assert!(commit_raw.contains("tree ") && commit_raw.contains("feat 2"));

        // `ls-files --others --exclude-standard`
        fs::write(repo.join(".gitignore"), "ignored.log\n").unwrap();
        fs::write(repo.join("ignored.log"), "skip\n").unwrap();
        fs::write(repo.join("untracked.txt"), "show\n").unwrap();
        let (code, others, _) = run_cli(&repo, &["ls-files", "--others", "--exclude-standard"]);
        assert_eq!(code, 0);
        assert!(others.contains("untracked.txt"));
        assert!(!others.contains("ignored.log"));

        // `ls-tree -r <rev>`
        let (code, ls_t, _) = run_cli(&repo, &["ls-tree", "-r", "HEAD"]);
        assert_eq!(code, 0);
        assert!(ls_t.contains("blob ") && ls_t.contains("\tdir/file.txt"));

        // `config`
        let (code, out, err) = run_cli(&repo, &["config", "--get", "missing.key"]);
        assert_eq!(code, 1);
        assert!(out.is_empty() && err.is_empty());

        assert_eq!(run_cli(&repo, &["config", "custom.key", "custom_val"]).0, 0);
        let (code, val, _) = run_cli(&repo, &["config", "--get", "custom.key"]);
        assert_eq!(code, 0);
        assert_eq!(val.trim(), "custom_val");

        let (code, list_out, _) = run_cli(&repo, &["config", "--list"]);
        assert_eq!(code, 0);
        assert!(list_out.contains("custom.key=custom_val"));

        assert_eq!(run_cli(&repo, &["config", "--unset", "custom.key"]).0, 0);
        assert_eq!(run_cli(&repo, &["config", "--get", "custom.key"]).0, 1);

        // `symbolic-ref --short HEAD`
        let (code, sym, _) = run_cli(&repo, &["symbolic-ref", "--short", "HEAD"]);
        assert_eq!(code, 0);
        assert_eq!(sym.trim(), "feat");

        // `write-tree`, `read-tree`, `commit-tree`
        let (code, wt_oid, _) = run_cli(&repo, &["write-tree"]);
        assert_eq!(code, 0);
        let wt_oid = wt_oid.trim().to_string();
        assert_eq!(wt_oid.len(), 40);

        let (code, ct_oid, err) = run_cli(
            &repo,
            &["commit-tree", &wt_oid, "-p", &c2, "-m", "plumbing commit"],
        );
        assert_eq!(code, 0, "commit-tree failed: {err}");
        let ct_oid = ct_oid.trim().to_string();
        let (code, ct_msg, _) = run_cli(&repo, &["show", "--no-patch", "--format=%s", &ct_oid]);
        assert_eq!(code, 0);
        assert_eq!(ct_msg.trim(), "plumbing commit");

        assert_eq!(run_cli(&repo, &["read-tree", &c1]).0, 0);
        let (code, wt_c1, _) = run_cli(&repo, &["write-tree"]);
        assert_eq!(code, 0);
        let (_, c1_tree, _) = run_cli(&repo, &["rev-parse", &format!("{}^{{tree}}", c1)]);
        assert_eq!(wt_c1.trim(), c1_tree.trim());
    }

    #[test]
    fn test_porcelain_upgrades_merge_cherry_pick_clean_stash_and_unborn() {
        let tmp = TempDir::new("porcelain_upgrades");
        let bare_dir = tmp.path.join("remote.git");
        let seed_dir = tmp.path.join("seed");
        let repo = tmp.path.join("local");

        assert_eq!(
            run_cli(
                &tmp.path,
                &["init", "--bare", "-b", "main", bare_dir.to_str().unwrap()]
            )
            .0,
            0
        );
        let remote_url = format!("file://{}", bare_dir.display());
        assert_eq!(
            run_cli(&tmp.path, &["init", "-b", "main", seed_dir.to_str().unwrap()]).0,
            0
        );
        fs::write(seed_dir.join("base.txt"), "base\n").unwrap();
        assert_eq!(run_cli(&seed_dir, &["add", "base.txt"]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["commit", "-m", "base"]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["remote", "add", "origin", &remote_url]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["push", "-u", "origin", "main"]).0, 0);

        assert_eq!(
            run_cli(&tmp.path, &["clone", &remote_url, repo.to_str().unwrap()]).0,
            0
        );

        // `rev-parse --verify --quiet`, `@{u}`, `--abbrev-ref @{u}`
        let (code, out, err) = run_cli(&repo, &["rev-parse", "--verify", "--quiet", "refs/heads/nope"]);
        assert_eq!(code, 1);
        assert!(out.is_empty() && err.is_empty());

        let (code, up_oid, err) = run_cli(&repo, &["rev-parse", "@{u}"]);
        assert_eq!(code, 0, "rev-parse @{{u}} failed: {err}");
        assert_eq!(up_oid.trim().len(), 40);

        let (code, up_abbr, err) = run_cli(&repo, &["rev-parse", "--abbrev-ref", "@{u}"]);
        assert_eq!(code, 0, "rev-parse --abbrev-ref @{{u}} failed: {err}");
        assert_eq!(up_abbr.trim(), "origin/main");

        // `status -sb`, `--untracked-files=no`, `-- <path>`
        fs::write(repo.join("untracked.txt"), "u\n").unwrap();
        fs::write(repo.join("base.txt"), "base-mod\n").unwrap();
        let (code, sb, err) = run_cli(&repo, &["status", "-sb"]);
        assert_eq!(code, 0, "status -sb failed: {err}");
        assert!(sb.contains("## main...origin/main"), "got: {sb}");
        assert!(sb.contains("?? untracked.txt"));

        let (code, no_u, _) = run_cli(&repo, &["status", "--porcelain", "--untracked-files=no"]);
        assert_eq!(code, 0);
        assert!(!no_u.contains("untracked.txt"));
        assert!(no_u.contains(" M base.txt"));

        let (code, only_base, _) = run_cli(&repo, &["status", "--porcelain", "--", "base.txt"]);
        assert_eq!(code, 0);
        assert!(!only_base.contains("untracked.txt"));

        // `commit -a --no-verify`
        let (code, _, err) = run_cli(&repo, &["commit", "-a", "--no-verify", "-m", "mod base"]);
        assert_eq!(code, 0, "commit -a --no-verify failed: {err}");

        // `status -sb` shows ahead 1
        let (code, sb_ahead, _) = run_cli(&repo, &["status", "-sb"]);
        assert_eq!(code, 0);
        assert!(sb_ahead.contains("[ahead 1]"), "got: {sb_ahead}");

        // `clean -n` and `clean -fd`
        fs::create_dir_all(repo.join("ut_dir")).unwrap();
        fs::write(repo.join("ut_dir/nested.txt"), "x\n").unwrap();
        let (code, dry, err) = run_cli(&repo, &["clean", "-nd"]);
        assert_eq!(code, 0, "clean -nd failed: {err}");
        assert!(dry.contains("Would remove untracked.txt"));
        assert!(repo.join("untracked.txt").exists());

        let (code, cleaned, err) = run_cli(&repo, &["clean", "-fd"]);
        assert_eq!(code, 0, "clean -fd failed: {err}");
        assert!(cleaned.contains("Removing untracked.txt"));
        assert!(!repo.join("untracked.txt").exists());
        assert!(!repo.join("ut_dir").exists());

        // `branch -vv`, `--show-current`, `--format=%(refname:short)`, `branch -f <name> <start-point>`
        let (code, cur_b, _) = run_cli(&repo, &["branch", "--show-current"]);
        assert_eq!(code, 0);
        assert_eq!(cur_b.trim(), "main");

        let (code, bvv, _) = run_cli(&repo, &["branch", "-vv"]);
        assert_eq!(code, 0);
        assert!(bvv.contains("[origin/main: ahead 1]"), "got: {bvv}");

        assert_eq!(run_cli(&repo, &["branch", "side", "origin/main"]).0, 0);
        assert_eq!(run_cli(&repo, &["branch", "-f", "side", "HEAD"]).0, 0);
        let (code, bfmt, _) = run_cli(&repo, &["branch", "--format=%(refname:short)"]);
        assert_eq!(code, 0);
        assert!(bfmt.contains("main") && bfmt.contains("side"));

        // `tag --points-at <rev>` and `-a -m`
        assert_eq!(run_cli(&repo, &["tag", "-a", "v1.0.0", "-m", "release"]).0, 0);
        let (code, pts, _) = run_cli(&repo, &["tag", "--points-at", "HEAD"]);
        assert_eq!(code, 0);
        assert_eq!(pts.trim(), "v1.0.0");

        // `merge` (FF + normal + --ff-only) & `cherry-pick` (including empty detection)
        assert_eq!(run_cli(&repo, &["checkout", "-b", "cp-branch", "origin/main"]).0, 0);
        fs::write(repo.join("extra.txt"), "extra\n").unwrap();
        assert_eq!(run_cli(&repo, &["add", "extra.txt"]).0, 0);
        assert_eq!(run_cli(&repo, &["commit", "-m", "add extra"]).0, 0);
        let (_, cp_oid, _) = run_cli(&repo, &["rev-parse", "HEAD"]);
        let cp_oid = cp_oid.trim().to_string();

        assert_eq!(run_cli(&repo, &["checkout", "main"]).0, 0);
        let (code, _, err) = run_cli(&repo, &["cherry-pick", &cp_oid]);
        assert_eq!(code, 0, "cherry-pick failed: {err}");
        assert!(repo.join("extra.txt").exists());

        // Re-cherry-picking same commit detects empty cherry-pick
        let (code, _, err) = run_cli(&repo, &["cherry-pick", &cp_oid]);
        assert_ne!(code, 0);
        assert!(
            err.contains("previous cherry-pick is now empty"),
            "expected empty cherry-pick error, got: {err}"
        );

        // Diverged merge: `--ff-only` fails, normal merge succeeds
        assert_eq!(run_cli(&repo, &["checkout", "cp-branch"]).0, 0);
        fs::write(repo.join("cp_only.txt"), "1\n").unwrap();
        assert_eq!(run_cli(&repo, &["add", "cp_only.txt"]).0, 0);
        assert_eq!(run_cli(&repo, &["commit", "-m", "cp_only"]).0, 0);

        assert_eq!(run_cli(&repo, &["checkout", "main"]).0, 0);
        let (code, _, _) = run_cli(&repo, &["merge", "--ff-only", "cp-branch"]);
        assert_ne!(code, 0);
        let (code, merge_out, err) = run_cli(&repo, &["merge", "cp-branch"]);
        assert_eq!(code, 0, "merge failed: {err}");
        assert!(merge_out.contains("Merge made"));
        assert!(repo.join("cp_only.txt").exists());

        // `stash pop --index`
        fs::write(repo.join("base.txt"), "staged-stash\n").unwrap();
        assert_eq!(run_cli(&repo, &["add", "base.txt"]).0, 0);
        assert_eq!(run_cli(&repo, &["stash", "push"]).0, 0);
        let (code, _, err) = run_cli(&repo, &["stash", "pop", "--index"]);
        assert_eq!(code, 0, "stash pop --index failed: {err}");
        let (_, st_after, _) = run_cli(&repo, &["status", "--porcelain"]);
        assert!(st_after.contains("M  base.txt"), "expected staged restore, got: {st_after}");

        // Unborn HEAD edge cases
        let unborn_dir = tmp.path.join("unborn");
        assert_eq!(
            run_cli(&tmp.path, &["init", "-b", "main", unborn_dir.to_str().unwrap()]).0,
            0
        );
        let (code, sb_unborn, _) = run_cli(&unborn_dir, &["status", "-sb"]);
        assert_eq!(code, 0);
        assert!(sb_unborn.contains("No commits yet on main"), "got: {sb_unborn}");
        let (code, _, err) = run_cli(&unborn_dir, &["log", "-1"]);
        assert_ne!(code, 0);
        assert!(err.contains("does not have any commits yet"), "got: {err}");
    }

    #[test]
    fn test_review_regression_fixes() {
        let tmp = TempDir::new("review_fixes");
        let bare_dir = tmp.path.join("remote.git");
        let seed_dir = tmp.path.join("seed");
        let repo = tmp.path.join("local");
        let outside = tmp.path.join("outside_secret.txt");
        fs::write(&outside, "top-secret\n").unwrap();

        assert_eq!(
            run_cli(
                &tmp.path,
                &["init", "--bare", "-b", "main", bare_dir.to_str().unwrap()]
            )
            .0,
            0
        );
        let remote_url = format!("file://{}", bare_dir.display());
        assert_eq!(
            run_cli(&tmp.path, &["init", "-b", "main", seed_dir.to_str().unwrap()]).0,
            0
        );
        fs::write(seed_dir.join("shared.txt"), "v1\n").unwrap();
        assert_eq!(run_cli(&seed_dir, &["add", "shared.txt"]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["commit", "-m", "v1"]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["remote", "add", "origin", &remote_url]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["push", "-u", "origin", "main"]).0, 0);

        assert_eq!(
            run_cli(&tmp.path, &["clone", &remote_url, repo.to_str().unwrap()]).0,
            0
        );

        // 1. `--no-index` rejects symlinks escaping cwd/repo, outside paths, and directories
        #[cfg(unix)]
        {
            use std::os::unix::fs::symlink;
            let escape_link = repo.join("leak_link.txt");
            symlink(&outside, &escape_link).unwrap();
            let (code, out, err) = run_cli(
                &repo,
                &["diff", "--no-index", "--", "leak_link.txt", "/dev/null"],
            );
            assert_ne!(code, 0);
            assert!(out.is_empty());
            assert!(err.contains("outside allowed directory"), "got: {err}");
            fs::remove_file(&escape_link).unwrap();
        }
        let (code, _, err) = run_cli(
            &repo,
            &["diff", "--no-index", "--", "../outside_secret.txt", "/dev/null"],
        );
        assert_ne!(code, 0);
        assert!(err.contains("outside allowed directory"), "got: {err}");

        fs::create_dir_all(repo.join("adir")).unwrap();
        let (code, _, err) = run_cli(&repo, &["diff", "--no-index", "--", "adir", "/dev/null"]);
        assert_ne!(code, 0);
        assert!(err.contains("not a regular file"), "got: {err}");
        fs::remove_dir_all(repo.join("adir")).unwrap();

        // 2. Fast-forward `git merge` / `git pull` aborts cleanly without overwriting local dirty changes or advancing ref
        fs::write(seed_dir.join("shared.txt"), "v2-remote\n").unwrap();
        assert_eq!(run_cli(&seed_dir, &["add", "shared.txt"]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["commit", "-m", "v2"]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["tag", "v2-tag"]).0, 0);
        assert_eq!(run_cli(&seed_dir, &["push", "origin", "main"]).0, 0);
        assert_eq!(
            run_cli(&seed_dir, &["push", "origin", "refs/tags/v2-tag:refs/tags/v2-tag"]).0,
            0
        );

        let (_, head_before, _) = run_cli(&repo, &["rev-parse", "HEAD"]);
        fs::write(repo.join("shared.txt"), "local-dirty\n").unwrap();

        let (code, _, err) = run_cli(&repo, &["pull", "origin", "main"]);
        assert_ne!(code, 0, "pull must fail when local dirty file conflicts");
        assert!(!err.is_empty());
        let (_, head_after_pull, _) = run_cli(&repo, &["rev-parse", "HEAD"]);
        assert_eq!(head_before, head_after_pull, "HEAD must not advance on failed FF");
        assert_eq!(
            fs::read_to_string(repo.join("shared.txt")).unwrap(),
            "local-dirty\n",
            "local uncommitted changes must not be overwritten"
        );

        let (code, _, _) = run_cli(&repo, &["merge", "origin/main"]);
        assert_ne!(code, 0, "merge must fail when local dirty file conflicts");
        let (_, head_after_merge, _) = run_cli(&repo, &["rev-parse", "HEAD"]);
        assert_eq!(head_before, head_after_merge);
        assert_eq!(
            fs::read_to_string(repo.join("shared.txt")).unwrap(),
            "local-dirty\n"
        );

        // Restore clean state and verify `git checkout -b feat @{u}` and `git switch -c feat2 @{u}`
        assert_eq!(run_cli(&repo, &["checkout", "--", "shared.txt"]).0, 0);
        let (code, _, err) = run_cli(&repo, &["checkout", "-b", "feat", "@{u}"]);
        assert_eq!(code, 0, "checkout -b feat @{{u}} failed: {err}");
        assert_eq!(run_cli(&repo, &["checkout", "main"]).0, 0);
        let (code, _, err) = run_cli(&repo, &["switch", "-c", "feat2", "@{u}"]);
        assert_eq!(code, 0, "switch -c feat2 @{{u}} failed: {err}");

        // 3. `git rev-parse --verify --quiet @{u}` on branch without upstream returns exit 1 with empty stdout & stderr
        let (code, out, err) = run_cli(&repo, &["rev-parse", "--verify", "--quiet", "@{u}"]);
        assert_eq!(code, 1);
        assert!(out.is_empty(), "expected empty stdout, got: {out}");
        assert!(err.is_empty(), "expected empty stderr, got: {err}");

        // 4. `git pull` rejects extra positional refspecs and supports tag pull; `git commit` after conflicted merge makes 2-parent commit & cleans MERGE_HEAD
        assert_eq!(run_cli(&repo, &["checkout", "main"]).0, 0);
        let (code, _, err) = run_cli(&repo, &["pull", "origin", "main", "extra"]);
        assert_ne!(code, 0);
        assert!(err.contains("unexpected positional"), "got: {err}");

        // Fetch tags first, then pull a tag cleanly
        assert_eq!(run_cli(&repo, &["fetch", "origin", "--tags"]).0, 0);
        let (code, _, err) = run_cli(&repo, &["pull", "origin", "v2-tag"]);
        assert_eq!(code, 0, "pull origin v2-tag failed: {err}");
        assert_eq!(fs::read_to_string(repo.join("shared.txt")).unwrap(), "v2-remote\n");

        // Create conflicted merge on `main` vs `conflict-b`, resolve, and `git commit`
        let (_, main_base, _) = run_cli(&repo, &["rev-parse", "HEAD"]);
        let main_base = main_base.trim().to_string();
        assert_eq!(run_cli(&repo, &["checkout", "-b", "conflict-b"]).0, 0);
        fs::write(repo.join("shared.txt"), "from-b\n").unwrap();
        assert_eq!(run_cli(&repo, &["add", "shared.txt"]).0, 0);
        assert_eq!(run_cli(&repo, &["commit", "-m", "commit b"]).0, 0);

        assert_eq!(run_cli(&repo, &["checkout", "main"]).0, 0);
        fs::write(repo.join("shared.txt"), "from-main\n").unwrap();
        assert_eq!(run_cli(&repo, &["add", "shared.txt"]).0, 0);
        assert_eq!(run_cli(&repo, &["commit", "-m", "commit main"]).0, 0);

        let (code, _, err) = run_cli(&repo, &["merge", "conflict-b"]);
        assert_ne!(code, 0);
        assert!(err.contains("CONFLICT"), "got: {err}");

        // Cannot commit while unmerged
        let (code, _, err) = run_cli(&repo, &["commit", "-m", "unresolved"]);
        assert_ne!(code, 0);
        assert!(err.contains("unmerged"), "got: {err}");

        // Resolve conflict, stage, and commit -> 2-parent merge commit & MERGE_HEAD cleaned
        fs::write(repo.join("shared.txt"), "resolved\n").unwrap();
        assert_eq!(run_cli(&repo, &["add", "shared.txt"]).0, 0);
        let (code, _, err) = run_cli(&repo, &["commit", "-m", "merge conflict-b"]);
        assert_eq!(code, 0, "commit after merge conflict failed: {err}");
        let (_, parents_out, _) = run_cli(&repo, &["show", "--no-patch", "--format=%P", "HEAD"]);
        assert_eq!(
            parents_out.split_whitespace().count(),
            2,
            "expected 2-parent merge commit, got: {parents_out}"
        );
        assert!(!repo.join(".git/MERGE_HEAD").exists(), "MERGE_HEAD must be cleaned");
        let _ = main_base;

        // 6. Explicit errors for silent-ignore edge cases
        let (code, _, err) = run_cli(&repo, &["stash", "push", "-u"]);
        assert_ne!(code, 0);
        assert!(err.contains("unknown option"), "got: {err}");

        let (code, _, err) = run_cli(&repo, &["stash", "push", "shared.txt"]);
        assert_ne!(code, 0);
        assert!(err.contains("not supported"), "got: {err}");

        let (code, _, err) = run_cli(&repo, &["commit", "-m", "x", "shared.txt"]);
        assert_ne!(code, 0);
        assert!(err.contains("not supported"), "got: {err}");

        let (code, _, err) = run_cli(&repo, &["read-tree", "-m", "HEAD"]);
        assert_ne!(code, 0);
        assert!(err.contains("unknown option"), "got: {err}");

        // 7. `config --global` write errors instead of writing to local `.git/config`, and `--get` rejects value-pattern
        let (code, _, err) = run_cli(&repo, &["config", "--global", "user.name", "Global"]);
        assert_ne!(code, 0);
        assert!(err.contains("global git config is not available"), "got: {err}");

        let (code, _, err) = run_cli(&repo, &["config", "--get", "remote.origin.url", "file://"]);
        assert_ne!(code, 0);
        assert!(err.contains("value-pattern"), "got: {err}");

        // 10. Unborn HEAD: `rev-parse --symbolic-full-name HEAD` & bare `git reset`
        let unborn_dir = tmp.path.join("unborn_edge");
        assert_eq!(
            run_cli(&tmp.path, &["init", "-b", "main", unborn_dir.to_str().unwrap()]).0,
            0
        );
        let (code, sym_full, err) = run_cli(
            &unborn_dir,
            &["rev-parse", "--symbolic-full-name", "HEAD"],
        );
        assert_eq!(code, 0, "symbolic-full-name unborn HEAD failed: {err}");
        assert_eq!(sym_full, "refs/heads/main\n");

        fs::write(unborn_dir.join("staged.txt"), "hi\n").unwrap();
        assert_eq!(run_cli(&unborn_dir, &["add", "staged.txt"]).0, 0);
        let (code, _, err) = run_cli(&unborn_dir, &["reset"]);
        assert_eq!(code, 0, "bare reset on unborn HEAD failed: {err}");
        let (_, st_unborn, _) = run_cli(&unborn_dir, &["status", "--porcelain"]);
        assert!(st_unborn.contains("?? staged.txt"), "got: {st_unborn}");
    }

    fn run_cli_ex(
        cwd: &Path,
        args: &[&str],
        stdout_is_tty: bool,
        no_color: bool,
        term_cols: u16,
    ) -> (i32, String, String, bool) {
        run_cli_ex_with_policy(cwd, args, stdout_is_tty, no_color, term_cols, 0)
    }

    fn run_cli_ex_with_policy(
        cwd: &Path,
        args: &[&str],
        stdout_is_tty: bool,
        no_color: bool,
        term_cols: u16,
        pager_policy: u8,
    ) -> (i32, String, String, bool) {
        let c_args: Vec<CString> = args
            .iter()
            .map(|a| CString::new(*a).expect("arg CString"))
            .collect();
        let ptrs: Vec<*const c_char> = c_args.iter().map(|c| c.as_ptr()).collect();
        let c_cwd = CString::new(cwd.to_str().expect("utf8 path")).expect("cwd CString");

        let res = unsafe {
            vibearbor_git_cli_exec_ex(
                ptrs.len() as i32,
                ptrs.as_ptr(),
                c_cwd.as_ptr(),
                ptr::null(),
                ptr::null(),
                ptr::null(),
                ptr::null(),
                u8::from(stdout_is_tty),
                u8::from(no_color),
                term_cols,
                pager_policy,
            )
        };
        let code = res.exit_code;
        let wants_pager = res.wants_pager != 0;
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
        vibearbor_git_exec_result_free(res);
        (code, stdout, stderr, wants_pager)
    }

    #[test]
    fn test_color_and_auto_pager_policy() {
        let tmp = TempDir::new("color_pager");
        let bare_dir = tmp.path.join("remote.git");
        let repo = tmp.path.join("repo");

        assert_eq!(
            run_cli(
                &tmp.path,
                &["init", "--bare", "-b", "main", bare_dir.to_str().unwrap()]
            )
            .0,
            0
        );
        let remote_url = format!("file://{}", bare_dir.display());
        assert_eq!(
            run_cli(&tmp.path, &["init", "-b", "main", repo.to_str().unwrap()]).0,
            0
        );

        fs::write(
            repo.join("app.rs"),
            "fn main() {\n    let a = 1;\n    let b = 2;\n    let c = 3;\n    let d = 4;\n    let e = 5;\n    let x = 1;\n}\n",
        )
        .unwrap();
        assert_eq!(run_cli(&repo, &["add", "app.rs"]).0, 0);
        assert_eq!(run_cli(&repo, &["commit", "-m", "initial"]).0, 0);
        assert_eq!(run_cli(&repo, &["tag", "v1.0"]).0, 0);
        assert_eq!(
            run_cli(&repo, &["remote", "add", "origin", &remote_url]).0,
            0
        );
        assert_eq!(run_cli(&repo, &["push", "-u", "origin", "main"]).0, 0);

        // Create a second commit + stash + working tree edits
        fs::write(
            repo.join("app.rs"),
            "fn main() {\n    let a = 1;\n    let b = 2;\n    let c = 3;\n    let d = 4;\n    let e = 5;\n    let x = 2;\n    let y = 3;\n}\n",
        )
        .unwrap();
        assert_eq!(run_cli(&repo, &["add", "app.rs"]).0, 0);
        assert_eq!(run_cli(&repo, &["commit", "-m", "second"]).0, 0);

        // Stash an edit
        fs::write(
            repo.join("app.rs"),
            "fn main() {\n    let a = 1;\n    let b = 2;\n    let c = 3;\n    let d = 4;\n    let e = 5;\n    let stashed = 1;\n}\n",
        )
        .unwrap();
        assert_eq!(run_cli(&repo, &["stash", "push", "-m", "wip-stash"]).0, 0);

        // Create unstaged, staged, and untracked changes for status & diff
        fs::write(repo.join("staged.txt"), "staged\n").unwrap();
        assert_eq!(run_cli(&repo, &["add", "staged.txt"]).0, 0);
        fs::write(
            repo.join("app.rs"),
            "fn main() {\n    let a = 1;\n    let b = 2;\n    let c = 3;\n    let d = 4;\n    let e = 5;\n    let x = 99;\n    let y = 3;\n}\n",
        )
        .unwrap();
        fs::write(repo.join("untracked.txt"), "new\n").unwrap();

        // 1. Non-TTY default emits zero ANSI codes and wants_pager == false
        for args in [
            vec!["log", "-n", "2"],
            vec!["diff"],
            vec!["show", "HEAD"],
            vec!["status"],
            vec!["status", "-s"],
            vec!["branch", "-a"],
            vec!["stash", "list"],
        ] {
            let (code, out, err, pager) = run_cli_ex(&repo, &args, false, false, 80);
            assert_eq!(code, 0, "non-tty {args:?} failed: {err}");
            assert!(!out.contains('\x1b'), "unexpected ANSI in non-tty {args:?}: {out}");
            assert!(!pager, "unexpected wants_pager in non-tty {args:?}");
        }

        // 2. TTY log emits yellow commit, colored HEAD -> main decoration, and wants_pager == true
        let (code, log_tty, err, pager) = run_cli_ex(&repo, &["log", "-n", "2"], true, false, 100);
        assert_eq!(code, 0, "tty log failed: {err}");
        assert!(pager, "tty log must want pager");
        assert!(log_tty.contains("\x1b[33mcommit "), "got: {log_tty}");
        assert!(log_tty.contains("\x1b[1;36mHEAD -> \x1b[1;32mmain\x1b[m"), "got: {log_tty}");
        assert!(log_tty.contains("\x1b[1;31morigin/main\x1b[m"), "got: {log_tty}");
        assert!(log_tty.contains("\x1b[1;33mtag: v1.0\x1b[m"), "got: {log_tty}");

        // 3. TTY log --oneline and custom --format color placeholders
        let (_, oneline_tty, _, _) = run_cli_ex(&repo, &["log", "--oneline", "-n", "1"], true, false, 80);
        assert!(oneline_tty.contains("\x1b[33m"));
        assert!(oneline_tty.contains("HEAD -> "));

        let (_, fmt_tty, _, _) = run_cli_ex(
            &repo,
            &["log", "-n", "1", "--format=%C(red)%h%C(reset)%C(auto)%d %s"],
            true,
            false,
            80,
        );
        assert!(fmt_tty.contains("\x1b[31m"));
        assert!(fmt_tty.contains("\x1b[1;36mHEAD -> "));
        let (_, fmt_multi, _, _) = run_cli_ex(
            &repo,
            &["log", "-n", "1", "--format=%C(bold ul red)%h%Creset %Cyellow%s%Creset"],
            true,
            false,
            80,
        );
        assert!(fmt_multi.contains("\x1b[1;4;31m"));
        assert!(fmt_multi.contains("\x1b[33m"));
        let (_, fmt_plain, _, _) = run_cli_ex(
            &repo,
            &["log", "-n", "1", "--no-color", "--format=%C(red)%h%C(reset) %s"],
            true,
            false,
            80,
        );
        assert!(!fmt_plain.contains('\x1b'));
        assert!(!fmt_plain.contains("%C"));

        // 4. TTY diff, show, diff --stat, and diff --no-index
        let (code, diff_tty, _, pager) = run_cli_ex(&repo, &["diff"], true, false, 100);
        assert_eq!(code, 0);
        assert!(pager);
        assert!(diff_tty.contains("\x1b[1mdiff --git "));
        assert!(diff_tty.contains("\x1b[36m@@ "));
        assert!(diff_tty.contains("\x1b[32m+    let x = 99;\x1b[m\n"));
        assert!(diff_tty.contains("\x1b[31m-    let x = 2;\x1b[m\n"));
        // Trailing context after closing @@ must stay uncolored
        assert!(diff_tty.contains("@@\x1b[m fn main()"));

        let (code, stat_tty, _, pager) = run_cli_ex(&repo, &["diff", "--stat"], true, false, 80);
        assert_eq!(code, 0);
        assert!(pager);
        assert!(stat_tty.contains("\x1b[32m+\x1b[m"));
        assert!(stat_tty.contains("\x1b[31m-\x1b[m"));

        let (code, show_tty, _, pager) = run_cli_ex(&repo, &["show", "HEAD"], true, false, 80);
        assert_eq!(code, 0);
        assert!(pager);
        assert!(show_tty.contains("\x1b[33mcommit "));
        assert!(show_tty.contains("\x1b[32m+"));

        fs::write(repo.join("left.txt"), "one\n").unwrap();
        fs::write(repo.join("right.txt"), "two\n").unwrap();
        let (code, noidx_tty, err, pager) = run_cli_ex(
            &repo,
            &["diff", "--no-index", "--", "left.txt", "right.txt"],
            true,
            false,
            80,
        );
        assert_eq!(code, 1);
        assert!(err.is_empty());
        assert!(pager, "diff --no-index with exit 1 & empty stderr must page on TTY");
        assert!(noidx_tty.contains("\x1b[31m-one\x1b[m"));
        assert!(noidx_tty.contains("\x1b[32m+two\x1b[m"));

        // 5. status: long & -s colored on TTY, --porcelain NEVER colored even with --color=always
        let (_, st_long, _, st_pager) = run_cli_ex(&repo, &["status"], true, false, 80);
        assert!(!st_pager);
        assert!(st_long.contains("\x1b[32m\tAdded:   staged.txt\x1b[m"));
        assert!(st_long.contains("\x1b[31m\tModified:   app.rs\x1b[m"));
        assert!(st_long.contains("\x1b[31m\tuntracked.txt\x1b[m"));

        let (_, st_short, _, _) = run_cli_ex(&repo, &["status", "-s", "-b"], true, false, 80);
        assert!(st_short.contains("## \x1b[32mmain\x1b[m...\x1b[31morigin/main\x1b[m"));
        assert!(st_short.contains("\x1b[32mA\x1b[m "));
        assert!(st_short.contains(" \x1b[31mM\x1b[m app.rs"));
        assert!(st_short.contains("\x1b[31m??\x1b[m untracked.txt"));

        let (_, st_porcelain, _, _) =
            run_cli_ex(&repo, &["status", "--porcelain", "--color=always"], true, false, 80);
        assert!(!st_porcelain.contains('\x1b'), "porcelain must NEVER emit ANSI");

        // 6. branch: colored list, uncolored --show-current & --format, pager list-only
        let (_, br_list, _, br_pager) = run_cli_ex(&repo, &["branch", "-a", "-vv"], true, false, 80);
        assert!(br_pager);
        assert!(br_list.contains("* \x1b[32mmain\x1b[m"));
        assert!(br_list.contains("  \x1b[31mremotes/origin/main\x1b[m"));
        assert!(br_list.contains("[\x1b[34morigin/main\x1b[m"));

        let (_, br_cur, _, cur_pager) =
            run_cli_ex(&repo, &["branch", "--show-current", "--color=always"], true, false, 80);
        assert!(!cur_pager);
        assert_eq!(br_cur, "main\n");

        let (_, br_fmt, _, _) = run_cli_ex(
            &repo,
            &["branch", "--format=%(refname:short)", "--color=always"],
            true,
            false,
            80,
        );
        assert!(!br_fmt.contains('\x1b'));

        let (code, _, _, create_pager) =
            run_cli_ex(&repo, &["branch", "topic"], true, false, 80);
        assert_eq!(code, 0);
        assert!(!create_pager);
        let (code, _, _, del_pager) =
            run_cli_ex(&repo, &["branch", "-d", "topic"], true, false, 80);
        assert_eq!(code, 0);
        assert!(!del_pager);

        // 7. tag list vs create/delete & stash list/show
        let (_, _, _, tag_list_pager) = run_cli_ex(&repo, &["tag"], true, false, 80);
        assert!(tag_list_pager);
        let (_, _, _, tag_create_pager) = run_cli_ex(&repo, &["tag", "v2.0"], true, false, 80);
        assert!(!tag_create_pager);

        let (_, stash_list_tty, _, stash_list_pager) =
            run_cli_ex(&repo, &["stash", "list"], true, false, 80);
        assert!(stash_list_pager);
        assert!(stash_list_tty.contains("\x1b[33mstash@{0}\x1b[m:"));

        let (_, stash_show_tty, _, stash_show_pager) =
            run_cli_ex(&repo, &["stash", "show", "-p"], true, false, 80);
        assert!(stash_show_pager);
        assert!(stash_show_tty.contains("\x1b[32m+    let stashed = 1;\x1b[m"));

        // 8. Color precedence & invalid --color=<bad>
        let (_, out_no_color_flag, _, _) =
            run_cli_ex(&repo, &["log", "-n", "1", "--no-color"], true, false, 80);
        assert!(!out_no_color_flag.contains('\x1b'));

        let (_, out_never_flag, _, _) =
            run_cli_ex(&repo, &["log", "-n", "1", "--color=never"], true, false, 80);
        assert!(!out_never_flag.contains('\x1b'));

        let (_, out_env_no_color, _, _) =
            run_cli_ex(&repo, &["log", "-n", "1"], true, true, 80);
        assert!(!out_env_no_color.contains('\x1b'));

        let (_, out_cfg_never, _, _) =
            run_cli_ex(&repo, &["-c", "color.ui=never", "log", "-n", "1"], true, false, 80);
        assert!(!out_cfg_never.contains('\x1b'));

        let (_, out_always_nontty, _, _) =
            run_cli_ex(&repo, &["log", "-n", "1", "--color=always"], false, false, 80);
        assert!(out_always_nontty.contains("\x1b[33mcommit "));

        let (_, out_cfg_always_nontty, _, _) =
            run_cli_ex(&repo, &["-c", "color.ui=always", "log", "-n", "1"], false, false, 80);
        assert!(out_cfg_always_nontty.contains("\x1b[33mcommit "));

        let (bad_code, _, bad_err, _) =
            run_cli_ex(&repo, &["diff", "--color=bogus"], true, false, 80);
        assert_ne!(bad_code, 0);
        assert!(bad_err.contains("always"));

        // 9. Pager overrides: -P, core.pager=cat, pager.log=false, -p status
        let (_, _, _, p_no_pager) = run_cli_ex(&repo, &["-P", "log", "-n", "1"], true, false, 80);
        assert!(!p_no_pager);

        let (_, _, _, p_core_cat) =
            run_cli_ex(&repo, &["-c", "core.pager=cat", "log", "-n", "1"], true, false, 80);
        assert!(!p_core_cat);

        let (_, _, _, p_log_false) =
            run_cli_ex(&repo, &["-c", "pager.log=false", "log", "-n", "1"], true, false, 80);
        assert!(!p_log_false);

        let (_, _, _, p_force_status) =
            run_cli_ex(&repo, &["-p", "status"], true, false, 80);
        assert!(p_force_status);

        // 10. pager.<cmd>=cat / empty & GIT_PAGER > core.pager > PAGER precedence via pager_policy
        let (_, _, _, p_log_cat) =
            run_cli_ex(&repo, &["-c", "pager.log=cat", "log", "-n", "1"], true, false, 80);
        assert!(!p_log_cat);

        let (_, _, _, p_diff_empty) =
            run_cli_ex(&repo, &["-c", "pager.diff=", "diff"], true, false, 80);
        assert!(!p_diff_empty);

        // GIT_PAGER=less (policy 1) + core.pager=cat => wants_pager == true
        let (_, _, _, p_git_pager_wins_over_core) = run_cli_ex_with_policy(
            &repo,
            &["-c", "core.pager=cat", "log", "-n", "1"],
            true,
            false,
            80,
            1,
        );
        assert!(p_git_pager_wins_over_core);

        // -P still wins over GIT_PAGER=less (policy 1)
        let (_, _, _, p_no_pager_wins_over_policy1) =
            run_cli_ex_with_policy(&repo, &["-P", "log", "-n", "1"], true, false, 80, 1);
        assert!(!p_no_pager_wins_over_policy1);

        // GIT_PAGER=cat (policy 2) + core.pager=less => wants_pager == false
        let (_, _, _, p_git_pager_cat_wins) = run_cli_ex_with_policy(
            &repo,
            &["-c", "core.pager=less", "log", "-n", "1"],
            true,
            false,
            80,
            2,
        );
        assert!(!p_git_pager_cat_wins);

        // PAGER=cat (policy 3) + core.pager=less => wants_pager == true
        let (_, _, _, p_core_wins_over_pager_cat) = run_cli_ex_with_policy(
            &repo,
            &["-c", "core.pager=less", "log", "-n", "1"],
            true,
            false,
            80,
            3,
        );
        assert!(p_core_wins_over_pager_cat);

        // PAGER=cat (policy 3) with no core.pager => wants_pager == false
        let (_, _, _, p_pager_cat_no_core) =
            run_cli_ex_with_policy(&repo, &["log", "-n", "1"], true, false, 80, 3);
        assert!(!p_pager_cat_no_core);
    }

    #[test]
    fn test_rebase_linear_onto_applied_and_conflict_continue_skip_abort() {
        let (_tmp, repo_dir) = init_repo_with_files("rebase_suite", &[("base.txt", "base\n")]);
        let (_, base_oid, _) = run_cli(&repo_dir, &["rev-parse", "HEAD"]);
        let base_oid = base_oid.trim().to_string();

        // Interactive rebase returns explicit error
        let (code, _, err) = run_cli(&repo_dir, &["rebase", "-i", "main"]);
        assert_ne!(code, 0);
        assert!(err.contains("interactive rebase"), "got: {err}");

        // State guards when clean: `--continue`, `--abort`, `--skip` must fail cleanly
        for flag in ["--continue", "--abort", "--skip"] {
            let (code, _, err) = run_cli(&repo_dir, &["rebase", flag]);
            assert_ne!(code, 0);
            assert!(err.contains("No rebase in progress"), "flag={flag} got: {err}");
        }

        // 1. Linear rebase of feature (2 commits with custom author) onto main
        assert_eq!(run_cli(&repo_dir, &["checkout", "-b", "feature"]).0, 0);
        fs::write(repo_dir.join("f1.txt"), "f1\n").unwrap();
        assert_eq!(run_cli(&repo_dir, &["add", "f1.txt"]).0, 0);
        assert_eq!(
            run_cli(
                &repo_dir,
                &[
                    "-c",
                    "user.name=Custom Author",
                    "-c",
                    "user.email=custom@example.com",
                    "commit",
                    "-m",
                    "feature commit 1",
                ]
            )
            .0,
            0
        );
        fs::write(repo_dir.join("f2.txt"), "f2\n").unwrap();
        assert_eq!(run_cli(&repo_dir, &["add", "f2.txt"]).0, 0);
        assert_eq!(run_cli(&repo_dir, &["commit", "-m", "feature commit 2"]).0, 0);

        assert_eq!(run_cli(&repo_dir, &["checkout", "main"]).0, 0);
        fs::write(repo_dir.join("m2.txt"), "m2\n").unwrap();
        assert_eq!(run_cli(&repo_dir, &["add", "m2.txt"]).0, 0);
        assert_eq!(run_cli(&repo_dir, &["commit", "-m", "main commit 2"]).0, 0);
        let (_, m2_oid, _) = run_cli(&repo_dir, &["rev-parse", "HEAD"]);
        let m2_oid = m2_oid.trim().to_string();

        // Rebase `feature` from `main` using `git rebase <upstream> refs/heads/feature` (must NOT detach HEAD)
        let (code, out, err) = run_cli(&repo_dir, &["rebase", "main", "refs/heads/feature"]);
        assert_eq!(code, 0, "rebase main refs/heads/feature failed: {err}");
        assert!(out.contains("refs/heads/feature"), "got: {out}");
        let (_, cur_branch, _) = run_cli(&repo_dir, &["rev-parse", "--abbrev-ref", "HEAD"]);
        assert_eq!(cur_branch.trim(), "feature");
        let (_, parent2, _) = run_cli(&repo_dir, &["rev-parse", "HEAD~2"]);
        assert_eq!(parent2.trim(), m2_oid);
        let (_, author_info, _) =
            run_cli(&repo_dir, &["show", "--no-patch", "--format=%an <%ae> %s", "HEAD~1"]);
        assert_eq!(
            author_info.trim(),
            "Custom Author <custom@example.com> feature commit 1"
        );

        // `git rebase <upstream> @` preserves symbolic branch ref
        let (code, out, err) = run_cli(&repo_dir, &["rebase", "main", "@"]);
        assert_eq!(code, 0, "rebase main @ failed: {err}");
        assert!(out.contains("up to date") || out.contains("refs/heads/feature"), "got: {out}");
        let (_, cur_branch_at, _) = run_cli(&repo_dir, &["rev-parse", "--abbrev-ref", "HEAD"]);
        assert_eq!(cur_branch_at.trim(), "feature");

        // 2. Already-applied commit (`ErrorCode::Applied`) skipped cleanly
        assert_eq!(run_cli(&repo_dir, &["checkout", "-b", "applied_topic", "main"]).0, 0);
        fs::write(repo_dir.join("dup.txt"), "dup\n").unwrap();
        assert_eq!(run_cli(&repo_dir, &["add", "dup.txt"]).0, 0);
        assert_eq!(run_cli(&repo_dir, &["commit", "-m", "dup commit"]).0, 0);
        fs::write(repo_dir.join("extra.txt"), "extra\n").unwrap();
        assert_eq!(run_cli(&repo_dir, &["add", "extra.txt"]).0, 0);
        assert_eq!(run_cli(&repo_dir, &["commit", "-m", "extra commit"]).0, 0);

        assert_eq!(run_cli(&repo_dir, &["checkout", "main"]).0, 0);
        fs::write(repo_dir.join("dup.txt"), "dup\n").unwrap();
        assert_eq!(run_cli(&repo_dir, &["add", "dup.txt"]).0, 0);
        assert_eq!(run_cli(&repo_dir, &["commit", "-m", "dup upstream"]).0, 0);

        assert_eq!(run_cli(&repo_dir, &["checkout", "applied_topic"]).0, 0);
        let (code, _, err) = run_cli(&repo_dir, &["rebase", "main"]);
        assert_eq!(code, 0, "rebase with applied commit failed: {err}");
        let (_, log_out, _) = run_cli(&repo_dir, &["log", "--oneline", "-n", "2"]);
        assert!(log_out.contains("extra commit"));
        assert!(log_out.contains("dup upstream"));

        // 3. `git rebase --onto <newbase> <upstream>` and 3-arg `git rebase --onto <newbase> <upstream> <branch>`
        assert_eq!(run_cli(&repo_dir, &["checkout", "-b", "oldbase", &base_oid]).0, 0);
        fs::write(repo_dir.join("old.txt"), "old\n").unwrap();
        assert_eq!(run_cli(&repo_dir, &["add", "old.txt"]).0, 0);
        assert_eq!(run_cli(&repo_dir, &["commit", "-m", "oldbase commit"]).0, 0);
        assert_eq!(run_cli(&repo_dir, &["checkout", "-b", "topic_onto"]).0, 0);
        fs::write(repo_dir.join("topic_onto.txt"), "topic\n").unwrap();
        assert_eq!(run_cli(&repo_dir, &["add", "topic_onto.txt"]).0, 0);
        assert_eq!(run_cli(&repo_dir, &["commit", "-m", "topic onto commit"]).0, 0);

        let (code, _, err) = run_cli(&repo_dir, &["rebase", "--onto", "main", "oldbase"]);
        assert_eq!(code, 0, "rebase --onto failed: {err}");
        assert!(!repo_dir.join("old.txt").exists());
        assert!(repo_dir.join("topic_onto.txt").exists());
        let (_, main_oid, _) = run_cli(&repo_dir, &["rev-parse", "main"]);
        let (_, onto_parent, _) = run_cli(&repo_dir, &["rev-parse", "HEAD~1"]);
        assert_eq!(onto_parent.trim(), main_oid.trim());

        // 3-arg `--onto`: from `main`, rebase `topic_onto2` (branched off `oldbase`) onto `main`
        assert_eq!(run_cli(&repo_dir, &["checkout", "-b", "topic_onto2", "oldbase"]).0, 0);
        fs::write(repo_dir.join("topic_onto2.txt"), "t2\n").unwrap();
        assert_eq!(run_cli(&repo_dir, &["add", "topic_onto2.txt"]).0, 0);
        assert_eq!(run_cli(&repo_dir, &["commit", "-m", "topic onto2"]).0, 0);
        assert_eq!(run_cli(&repo_dir, &["checkout", "main"]).0, 0);
        let (code, out, err) = run_cli(
            &repo_dir,
            &["rebase", "--onto", "main", "oldbase", "topic_onto2"],
        );
        assert_eq!(code, 0, "3-arg rebase --onto failed: {err}");
        assert!(out.contains("refs/heads/topic_onto2"), "got: {out}");
        assert!(!repo_dir.join("old.txt").exists());
        assert!(repo_dir.join("topic_onto2.txt").exists());
        let (_, onto2_parent, _) = run_cli(&repo_dir, &["rev-parse", "HEAD~1"]);
        assert_eq!(onto2_parent.trim(), main_oid.trim());

        // 4. Default upstream `@{u}` rebase and 0-arg `git rebase --onto <newbase>`
        assert_eq!(run_cli(&repo_dir, &["checkout", "-b", "tracked", &base_oid]).0, 0);
        assert_eq!(run_cli(&repo_dir, &["config", "branch.tracked.remote", "."]).0, 0);
        assert_eq!(
            run_cli(&repo_dir, &["config", "branch.tracked.merge", "refs/heads/main"]).0,
            0
        );
        fs::write(repo_dir.join("tracked.txt"), "tr\n").unwrap();
        assert_eq!(run_cli(&repo_dir, &["add", "tracked.txt"]).0, 0);
        assert_eq!(run_cli(&repo_dir, &["commit", "-m", "tracked commit"]).0, 0);
        let (code, _, err) = run_cli(&repo_dir, &["rebase"]);
        assert_eq!(code, 0, "default upstream rebase failed: {err}");
        let (_, tracked_parent, _) = run_cli(&repo_dir, &["rev-parse", "HEAD~1"]);
        assert_eq!(tracked_parent.trim(), main_oid.trim());

        // 0-arg `git rebase --onto feature` using `tracked`'s configured `@{u}` (`main`) as <upstream>
        fs::write(repo_dir.join("tracked2.txt"), "tr2\n").unwrap();
        assert_eq!(run_cli(&repo_dir, &["add", "tracked2.txt"]).0, 0);
        assert_eq!(run_cli(&repo_dir, &["commit", "-m", "tracked commit 2"]).0, 0);
        let (_, feature_oid, _) = run_cli(&repo_dir, &["rev-parse", "feature"]);
        let (code, _, err) = run_cli(&repo_dir, &["rebase", "--onto", "feature"]);
        assert_eq!(code, 0, "0-arg rebase --onto failed: {err}");
        let (_, onto_feat_parent, _) = run_cli(&repo_dir, &["rev-parse", "HEAD~2"]);
        assert_eq!(onto_feat_parent.trim(), feature_oid.trim());

        // 5. Conflict pause -> status -> guard against starting another rebase -> abort, continue, and skip (with leaked-file guard)
        assert_eq!(run_cli(&repo_dir, &["checkout", "main"]).0, 0);
        fs::write(repo_dir.join("conflict.txt"), "base line\n").unwrap();
        assert_eq!(run_cli(&repo_dir, &["add", "conflict.txt"]).0, 0);
        assert_eq!(run_cli(&repo_dir, &["commit", "-m", "conflict base"]).0, 0);

        assert_eq!(run_cli(&repo_dir, &["checkout", "-b", "conflict_branch"]).0, 0);
        fs::write(repo_dir.join("conflict.txt"), "branch edit\n").unwrap();
        fs::write(repo_dir.join("leaked_if_skipped.txt"), "should not survive skip\n").unwrap();
        assert_eq!(run_cli(&repo_dir, &["add", "-A"]).0, 0);
        assert_eq!(run_cli(&repo_dir, &["commit", "-m", "branch conflict"]).0, 0);
        fs::write(repo_dir.join("after_conflict.txt"), "after\n").unwrap();
        assert_eq!(run_cli(&repo_dir, &["add", "after_conflict.txt"]).0, 0);
        assert_eq!(run_cli(&repo_dir, &["commit", "-m", "after conflict"]).0, 0);
        let (_, orig_conflict_head, _) = run_cli(&repo_dir, &["rev-parse", "HEAD"]);
        let orig_conflict_head = orig_conflict_head.trim().to_string();

        assert_eq!(run_cli(&repo_dir, &["checkout", "main"]).0, 0);
        fs::write(repo_dir.join("conflict.txt"), "main edit\n").unwrap();
        assert_eq!(run_cli(&repo_dir, &["add", "conflict.txt"]).0, 0);
        assert_eq!(run_cli(&repo_dir, &["commit", "-m", "main conflict"]).0, 0);

        // Start rebase -> pauses on conflict
        assert_eq!(run_cli(&repo_dir, &["checkout", "conflict_branch"]).0, 0);
        let (code, _, err) = run_cli(&repo_dir, &["rebase", "main"]);
        assert_ne!(code, 0);
        assert!(err.contains("CONFLICT"), "got: {err}");
        assert!(err.contains("conflict.txt"), "got: {err}");

        let opened = git2::Repository::open(&repo_dir).unwrap();
        assert_eq!(opened.state(), git2::RepositoryState::RebaseMerge);
        drop(opened);

        // Reject starting a new rebase while already in rebase
        let (code, _, err) = run_cli(&repo_dir, &["rebase", "main"]);
        assert_ne!(code, 0);
        assert!(err.contains("not in a clean state"), "got: {err}");

        // `git status` shows "rebase in progress", while `--porcelain` is unchanged
        let (code, status_long, _) = run_cli(&repo_dir, &["status"]);
        assert_eq!(code, 0);
        assert!(status_long.starts_with("rebase in progress\n"), "got: {status_long}");
        let (code, status_porcelain, _) = run_cli(&repo_dir, &["status", "--porcelain"]);
        assert_eq!(code, 0);
        assert!(!status_porcelain.contains("rebase in progress"));
        assert!(status_porcelain.contains("UU conflict.txt"));

        // `git rebase --abort` restores exact original HEAD & worktree
        let (code, _, err) = run_cli(&repo_dir, &["rebase", "--abort"]);
        assert_eq!(code, 0, "rebase --abort failed: {err}");
        let opened = git2::Repository::open(&repo_dir).unwrap();
        assert_eq!(opened.state(), git2::RepositoryState::Clean);
        drop(opened);
        let (_, head_after_abort, _) = run_cli(&repo_dir, &["rev-parse", "HEAD"]);
        assert_eq!(head_after_abort.trim(), orig_conflict_head);
        assert_eq!(
            fs::read_to_string(repo_dir.join("conflict.txt")).unwrap(),
            "branch edit\n"
        );

        // Re-run and resolve via `git add` + `git rebase --continue`
        let (code, _, _) = run_cli(&repo_dir, &["rebase", "main"]);
        assert_ne!(code, 0);
        // `--continue` before resolving must fail
        let (code, _, err) = run_cli(&repo_dir, &["rebase", "--continue"]);
        assert_ne!(code, 0);
        assert!(err.contains("git add"), "got: {err}");

        fs::write(repo_dir.join("conflict.txt"), "resolved content\n").unwrap();
        assert_eq!(run_cli(&repo_dir, &["add", "conflict.txt"]).0, 0);
        let (code, out, err) = run_cli(&repo_dir, &["rebase", "--continue"]);
        assert_eq!(code, 0, "rebase --continue failed: {err}");
        assert!(out.contains("Successfully rebased"), "got: {out}");
        let opened = git2::Repository::open(&repo_dir).unwrap();
        assert_eq!(opened.state(), git2::RepositoryState::Clean);
        drop(opened);
        assert_eq!(
            fs::read_to_string(repo_dir.join("conflict.txt")).unwrap(),
            "resolved content\n"
        );
        assert!(repo_dir.join("after_conflict.txt").exists());

        // Reset back and test `git rebase --skip` — ensure `leaked_if_skipped.txt` is removed from worktree & index and does NOT leak into next commit
        assert_eq!(
            run_cli(&repo_dir, &["reset", "--hard", &orig_conflict_head]).0,
            0
        );
        let (code, _, _) = run_cli(&repo_dir, &["rebase", "main"]);
        assert_ne!(code, 0);
        assert!(repo_dir.join("leaked_if_skipped.txt").exists());
        let (code, out, err) = run_cli(&repo_dir, &["rebase", "--skip"]);
        assert_eq!(code, 0, "rebase --skip failed: {err}");
        assert!(out.contains("Successfully rebased"), "got: {out}");
        let opened = git2::Repository::open(&repo_dir).unwrap();
        assert_eq!(opened.state(), git2::RepositoryState::Clean);
        drop(opened);
        assert_eq!(
            fs::read_to_string(repo_dir.join("conflict.txt")).unwrap(),
            "main edit\n"
        );
        assert!(!repo_dir.join("leaked_if_skipped.txt").exists());
        let (_, head_files, _) = run_cli(&repo_dir, &["ls-tree", "--name-only", "-r", "HEAD"]);
        assert!(!head_files.contains("leaked_if_skipped.txt"), "got: {head_files}");
        assert!(repo_dir.join("after_conflict.txt").exists());

        // 6. Autostash persisted across conflict pause: `--abort` & `--continue` restore it, and pop conflict preserves `stash@{0}`
        assert_eq!(
            run_cli(&repo_dir, &["reset", "--hard", &orig_conflict_head]).0,
            0
        );
        fs::write(repo_dir.join("base.txt"), "autostash-dirty\n").unwrap();
        let (code, _, err) = run_cli(&repo_dir, &["rebase", "--autostash", "main"]);
        assert_ne!(code, 0);
        assert!(err.contains("stash@{0}"), "expected autostash note, got: {err}");
        // On `--abort`, autostash is restored cleanly
        let (code, _, err) = run_cli(&repo_dir, &["rebase", "--abort"]);
        assert_eq!(code, 0, "rebase --abort with autostash failed: {err}");
        assert_eq!(
            fs::read_to_string(repo_dir.join("base.txt")).unwrap(),
            "autostash-dirty\n"
        );
        let (_, stash_list, _) = run_cli(&repo_dir, &["stash", "list"]);
        assert!(stash_list.trim().is_empty(), "stash should be popped: {stash_list}");

        // On `--continue`, autostash is restored cleanly
        let (code, _, err) = run_cli(&repo_dir, &["rebase", "--autostash", "main"]);
        assert_ne!(code, 0);
        assert!(err.contains("stash@{0}"), "got: {err}");
        fs::write(repo_dir.join("conflict.txt"), "resolved with autostash\n").unwrap();
        assert_eq!(run_cli(&repo_dir, &["add", "conflict.txt"]).0, 0);
        let (code, out, err) = run_cli(&repo_dir, &["rebase", "--continue"]);
        assert_eq!(code, 0, "rebase --continue with autostash failed: {err}");
        assert!(out.contains("Successfully rebased"), "got: {out}");
        assert_eq!(
            fs::read_to_string(repo_dir.join("base.txt")).unwrap(),
            "autostash-dirty\n"
        );
        let (_, stash_list, _) = run_cli(&repo_dir, &["stash", "list"]);
        assert!(stash_list.trim().is_empty(), "stash should be popped: {stash_list}");

        // Pop conflict leaves `stash@{0}` intact with clear message
        assert_eq!(
            run_cli(&repo_dir, &["reset", "--hard", &orig_conflict_head]).0,
            0
        );
        fs::write(repo_dir.join("conflict.txt"), "local dirty conflict\n").unwrap();
        let (code, _, _) = run_cli(&repo_dir, &["rebase", "--autostash", "main"]);
        assert_ne!(code, 0);
        fs::write(repo_dir.join("conflict.txt"), "resolved content 2\n").unwrap();
        assert_eq!(run_cli(&repo_dir, &["add", "conflict.txt"]).0, 0);
        let (code, _, err) = run_cli(&repo_dir, &["rebase", "--continue"]);
        assert_ne!(code, 0);
        assert!(err.contains("stash@{0}"), "got: {err}");
        let (_, stash_list, _) = run_cli(&repo_dir, &["stash", "list"]);
        assert!(stash_list.contains("stash@{0}"), "stash@{{0}} should remain: {stash_list}");
        assert_eq!(run_cli(&repo_dir, &["stash", "drop"]).0, 0);
        assert_eq!(
            run_cli(&repo_dir, &["reset", "--hard", &orig_conflict_head]).0,
            0
        );

        // 7. Detached-HEAD rebase (including conflict -> `--abort` and `--continue`)
        assert_eq!(run_cli(&repo_dir, &["checkout", &orig_conflict_head]).0, 0);
        let (code, _, err) = run_cli(&repo_dir, &["rebase", "main"]);
        assert_ne!(code, 0);
        assert!(err.contains("CONFLICT"), "got: {err}");
        let (code, _, err) = run_cli(&repo_dir, &["rebase", "--abort"]);
        assert_eq!(code, 0, "detached rebase --abort failed: {err}");
        let (_, detached_head, _) = run_cli(&repo_dir, &["rev-parse", "HEAD"]);
        assert_eq!(detached_head.trim(), orig_conflict_head);

        let (code, _, _) = run_cli(&repo_dir, &["rebase", "main"]);
        assert_ne!(code, 0);
        fs::write(repo_dir.join("conflict.txt"), "detached resolved\n").unwrap();
        assert_eq!(run_cli(&repo_dir, &["add", "conflict.txt"]).0, 0);
        let (code, out, err) = run_cli(&repo_dir, &["rebase", "--continue"]);
        assert_eq!(code, 0, "detached rebase --continue failed: {err}");
        assert!(out.contains("updated HEAD"), "got: {out}");
        let opened = git2::Repository::open(&repo_dir).unwrap();
        assert!(opened.head_detached().unwrap());
        assert_eq!(opened.state(), git2::RepositoryState::Clean);
    }

    #[test]
    fn test_app_store_compliance_no_forbidden_process_or_dl_apis() {
        let src_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
        let forbidden: [String; 12] = [
            concat!("std::process::", "Command").to_string(),
            concat!("posix_", "spawn").to_string(),
            concat!("posix_", "spawnp").to_string(),
            concat!("execve", "(").to_string(),
            concat!("libc::", "fork").to_string(),
            concat!("stat", "fs").to_string(),
            concat!("stat", "vfs").to_string(),
            concat!("po", "pen").to_string(),
            concat!("sys", "tem(").to_string(),
            concat!("dl", "open").to_string(),
            concat!("dl", "sym").to_string(),
            concat!("mpro", "tect").to_string(),
        ];

        let mut scanned_files = 0usize;
        for entry in fs::read_dir(&src_dir).expect("read src dir") {
            let path = entry.expect("dir entry").path();
            if path.extension().and_then(|s| s.to_str()) != Some("rs") {
                continue;
            }
            scanned_files += 1;
            let content = fs::read_to_string(&path).expect("read rust source");
            for needle in &forbidden {
                assert!(
                    !content.contains(needle.as_str()),
                    "App Store compliance violation in {}: found '{}'",
                    path.display(),
                    needle
                );
            }
        }
        assert!(scanned_files > 0, "expected at least one .rs file in src/");
    }

    #[test]
    fn test_dangerous_git_config_denylist_and_ephemeral_pager_allowlist() {
        let (_tmp, repo) = init_repo_with_files("config_denylist", &[("README.md", "hi\n")]);

        // Pre-seed a dangerous key directly via git2::Config to test `--unset` denial and `--get` allowance.
        {
            let opened = git2::Repository::open(&repo).unwrap();
            let local_cfg_path = opened.path().join("config");
            let mut cfg = git2::Config::open(&local_cfg_path).unwrap();
            cfg.set_str("core.pager", "cat").unwrap();
            cfg.set_str("core.hooksPath", "/tmp/preseeded-hooks").unwrap();
        }

        let dangerous_keys = [
            "core.hooksPath",
            "Core.HooksPath",
            "core.pager",
            "core.editor",
            "core.sshCommand",
            "core.fsmonitor",
            "core.filemode",
            "core.worktree",
            "core.bare",
            "alias.x",
            "filter.lfs.clean",
            "diff.x.textconv",
            "diff.x.command",
            "merge.x.driver",
            "url.https://example.com.insteadOf",
            "credential.helper",
            "include.path",
            "includeIf.gitdir:foo.path",
            "protocol.file.allow",
            "http.https://example.com.proxy",
            "gpg.program",
            "pager.log",
        ];

        for key in dangerous_keys {
            let (code, _, err) = run_cli(&repo, &["config", key, "evil"]);
            assert_ne!(code, 0, "expected set denial for key '{key}'");
            assert!(
                err.contains("prohibited") && err.contains(key),
                "expected prohibition message for set '{key}', got: {err}"
            );

            let (code, _, err) = run_cli(&repo, &["config", "--unset", key]);
            assert_ne!(code, 0, "expected --unset denial for key '{key}'");
            assert!(
                err.contains("prohibited") && err.contains(key),
                "expected prohibition message for --unset '{key}', got: {err}"
            );
        }

        // Dangerous `-c` overrides must be rejected.
        for override_arg in [
            "core.sshCommand=evil",
            "core.pager=sh -c evil",
            "alias.co=checkout",
            "core.hooksPath=/tmp",
            "http.https://example.com.proxy=http://127.0.0.1:8080",
        ] {
            let (code, _, err) = run_cli(&repo, &["-c", override_arg, "log", "-n", "1"]);
            assert_ne!(code, 0, "expected -c denial for '{override_arg}'");
            assert!(
                err.contains("prohibited"),
                "expected prohibition message for '-c {override_arg}', got: {err}"
            );
        }

        // Safe keys remain allowed on write, read, and unset.
        for (key, val) in [
            ("user.name", "Alice"),
            ("user.email", "alice@example.com"),
            ("pull.rebase", "true"),
            ("rebase.autostash", "true"),
            ("branch.main.rebase", "true"),
            ("custom.key", "custom_val"),
        ] {
            let (code, _, err) = run_cli(&repo, &["config", key, val]);
            assert_eq!(code, 0, "expected set allowed for '{key}': {err}");
            let (code, out, err) = run_cli(&repo, &["config", "--get", key]);
            assert_eq!(code, 0, "expected --get allowed for '{key}': {err}");
            assert_eq!(out.trim(), val);
        }

        // Read-only `--get` on dangerous keys remains allowed.
        let (code, pager_val, err) = run_cli(&repo, &["config", "--get", "core.pager"]);
        assert_eq!(code, 0, "expected --get core.pager allowed: {err}");
        assert_eq!(pager_val.trim(), "cat");

        // Safe ephemeral `-c` pager overrides remain allowed.
        for safe_pager in ["core.pager=cat", "core.pager=less", "pager.log=false"] {
            let (code, _, err) = run_cli(&repo, &["-c", safe_pager, "log", "-n", "1"]);
            assert_eq!(code, 0, "expected safe -c '{safe_pager}' allowed: {err}");
        }
    }

    #[test]
    fn test_config_unknown_option_returns_129() {
        let tmp = TempDir::new("cfg_unknown_opt");
        let repo = tmp.path.join("repo");
        assert_eq!(
            run_cli(&tmp.path, &["init", "-b", "main", repo.to_str().unwrap()]).0,
            0
        );

        let (code, out, err) = run_cli(&repo, &["config", "--list", "--show-origin"]);
        assert_eq!(code, 129, "expected exit code 129, got {code}, stderr={err}");
        assert!(out.is_empty(), "expected empty stdout, got: {out}");
        assert!(
            err.contains("unknown option '--show-origin'"),
            "expected stderr to mention unknown option '--show-origin', got: {err}"
        );
    }
}
