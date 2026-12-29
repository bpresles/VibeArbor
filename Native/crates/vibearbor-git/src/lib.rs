mod cli;
mod models;
mod ops;
mod remote;

use crate::cli::{execute_cli, version_string, CliOutput};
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
        if argc < 0 {
            return error_result(129, "invalid negative argc");
        }
        if argc > 0 && argv.is_null() {
            return error_result(129, "null argv pointer with non-zero argc");
        }

        let cwd_str = match unsafe { required_str(cwd, "cwd") } {
            Ok(s) if !s.is_empty() => s,
            Ok(_) => return error_result(129, "empty cwd path"),
            Err(e) => return error_result(129, &e),
        };

        let mut args = Vec::with_capacity(argc as usize);
        for idx in 0..(argc as usize) {
            let arg_ptr = unsafe { *argv.add(idx) };
            match unsafe { required_str(arg_ptr, "argv[i]") } {
                Ok(s) => args.push(s),
                Err(e) => return error_result(129, &e),
            }
        }

        let auth = AuthConfig {
            ssh_privkey_pem: match unsafe { optional_str(ssh_privkey_pem, "ssh_privkey_pem") } {
                Ok(v) => v,
                Err(e) => return error_result(129, &e),
            },
            ssh_pubkey: match unsafe { optional_str(ssh_pubkey, "ssh_pubkey") } {
                Ok(v) => v,
                Err(e) => return error_result(129, &e),
            },
            https_user: match unsafe { optional_str(https_user, "https_user") } {
                Ok(v) => v,
                Err(e) => return error_result(129, &e),
            },
            https_token: match unsafe { optional_str(https_token, "https_token") } {
                Ok(v) => v,
                Err(e) => return error_result(129, &e),
            },
        };

        let out = execute_cli(&args, Path::new(&cwd_str), &auth);
        result_from_cli(out)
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
}
