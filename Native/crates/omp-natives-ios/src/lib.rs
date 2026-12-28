//! Pure-Rust C ABI native tools for VibeArbor `AgentRuntimeWorker` (`vibearbor_omp_ffi.h`).

mod diff;
mod hashline;
mod sandbox;
mod search;

use std::ffi::{c_char, CStr, CString};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::ptr;

const OMP_NATIVES_VERSION: &[u8] = b"vibearbor-omp-natives 0.1.0 (zero-fork iPadOS)\0";

/// C-compatible result struct matching `VibeArborOmpResult`.
#[repr(C)]
pub struct VibeArborOmpResult {
    pub exit_code: i32,
    pub stdout_utf8: *mut c_char,
    pub stderr_utf8: *mut c_char,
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

fn ok_result(stdout: &str) -> VibeArborOmpResult {
    VibeArborOmpResult {
        exit_code: 0,
        stdout_utf8: into_c_string_ptr(stdout),
        stderr_utf8: into_c_string_ptr(""),
    }
}

fn err_result(exit_code: i32, stderr: &str) -> VibeArborOmpResult {
    VibeArborOmpResult {
        exit_code,
        stdout_utf8: into_c_string_ptr(""),
        stderr_utf8: into_c_string_ptr(stderr),
    }
}

unsafe fn parse_c_str<'a>(ptr: *const c_char, name: &str) -> Result<&'a str, String> {
    if ptr.is_null() {
        return Err(format!("null pointer passed for '{name}'"));
    }
    // SAFETY: Caller guarantees non-null `ptr` is a valid NUL-terminated C string.
    unsafe { CStr::from_ptr(ptr) }
        .to_str()
        .map_err(|_| format!("invalid UTF-8 in '{name}'"))
}

/// Returns a static NUL-terminated version string for `omp-natives-ios`.
#[no_mangle]
pub extern "C" fn vibearbor_omp_natives_version() -> *const c_char {
    OMP_NATIVES_VERSION.as_ptr().cast()
}

/// Reads lines from `relative_path` inside `worktree_root` annotated with hashline anchors (`12#a3f|...`).
///
/// # Safety
/// `worktree_root` and `relative_path` must be valid NUL-terminated UTF-8 strings.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_omp_hashline_read(
    worktree_root: *const c_char,
    relative_path: *const c_char,
    start_line: i32,
    end_line: i32,
) -> VibeArborOmpResult {
    let res = catch_unwind(AssertUnwindSafe(|| {
        let root = match unsafe { parse_c_str(worktree_root, "worktree_root") } {
            Ok(s) => s,
            Err(e) => return err_result(2, &format!("{e}\n")),
        };
        let rel = match unsafe { parse_c_str(relative_path, "relative_path") } {
            Ok(s) => s,
            Err(e) => return err_result(2, &format!("{e}\n")),
        };
        match hashline::hashline_read(root, rel, start_line, end_line) {
            Ok(out) => ok_result(&out),
            Err(e) => err_result(1, &format!("{e}\n")),
        }
    }));

    res.unwrap_or_else(|_| err_result(1, "vibearbor-omp-natives: panic recovered\n"))
}

/// Verifies all anchor hashes and atomically applies `edits_json` to `relative_path`,
/// returning a unified diff on stdout.
///
/// # Safety
/// `worktree_root`, `relative_path`, and `edits_json` must be valid NUL-terminated UTF-8 strings.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_omp_hashline_apply(
    worktree_root: *const c_char,
    relative_path: *const c_char,
    edits_json: *const c_char,
) -> VibeArborOmpResult {
    let res = catch_unwind(AssertUnwindSafe(|| {
        let root = match unsafe { parse_c_str(worktree_root, "worktree_root") } {
            Ok(s) => s,
            Err(e) => return err_result(2, &format!("{e}\n")),
        };
        let rel = match unsafe { parse_c_str(relative_path, "relative_path") } {
            Ok(s) => s,
            Err(e) => return err_result(2, &format!("{e}\n")),
        };
        let edits = match unsafe { parse_c_str(edits_json, "edits_json") } {
            Ok(s) => s,
            Err(e) => return err_result(2, &format!("{e}\n")),
        };
        match hashline::hashline_apply(root, rel, edits) {
            Ok(diff_text) => ok_result(&diff_text),
            Err(e) => err_result(1, &format!("{e}\n")),
        }
    }));

    res.unwrap_or_else(|_| err_result(1, "vibearbor-omp-natives: panic recovered\n"))
}

/// Computes a unified diff between `old_text` and `new_text`.
///
/// # Safety
/// All four string arguments must be valid NUL-terminated UTF-8 strings.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_omp_unified_diff(
    old_path: *const c_char,
    old_text: *const c_char,
    new_path: *const c_char,
    new_text: *const c_char,
) -> VibeArborOmpResult {
    let res = catch_unwind(AssertUnwindSafe(|| {
        let o_path = match unsafe { parse_c_str(old_path, "old_path") } {
            Ok(s) => s,
            Err(e) => return err_result(2, &format!("{e}\n")),
        };
        let o_text = match unsafe { parse_c_str(old_text, "old_text") } {
            Ok(s) => s,
            Err(e) => return err_result(2, &format!("{e}\n")),
        };
        let n_path = match unsafe { parse_c_str(new_path, "new_path") } {
            Ok(s) => s,
            Err(e) => return err_result(2, &format!("{e}\n")),
        };
        let n_text = match unsafe { parse_c_str(new_text, "new_text") } {
            Ok(s) => s,
            Err(e) => return err_result(2, &format!("{e}\n")),
        };
        let out = diff::unified_diff(o_path, o_text, n_path, n_text);
        ok_result(&out)
    }));

    res.unwrap_or_else(|_| err_result(1, "vibearbor-omp-natives: panic recovered\n"))
}

/// Recursively searches `worktree_root`, returning matches as JSON.
///
/// # Safety
/// `worktree_root` and `query` must be valid NUL-terminated UTF-8 strings.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_omp_workspace_search(
    worktree_root: *const c_char,
    query: *const c_char,
    is_regex: u8,
    max_results: i32,
) -> VibeArborOmpResult {
    let res = catch_unwind(AssertUnwindSafe(|| {
        let root = match unsafe { parse_c_str(worktree_root, "worktree_root") } {
            Ok(s) => s,
            Err(e) => return err_result(2, &format!("{e}\n")),
        };
        let q = match unsafe { parse_c_str(query, "query") } {
            Ok(s) => s,
            Err(e) => return err_result(2, &format!("{e}\n")),
        };
        match search::workspace_search(root, q, is_regex != 0, max_results) {
            Ok(json_out) => ok_result(&json_out),
            Err(e) => err_result(1, &format!("{e}\n")),
        }
    }));

    res.unwrap_or_else(|_| err_result(1, "vibearbor-omp-natives: panic recovered\n"))
}

/// Frees the heap-allocated UTF-8 strings inside `VibeArborOmpResult`.
///
/// # Safety
/// `result.stdout_utf8` and `result.stderr_utf8` must be null or previously
/// allocated by `omp-natives-ios` and not yet freed.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_omp_result_free(result: VibeArborOmpResult) {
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

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::path::{Path, PathBuf};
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
                "vibearbor-omp-{prefix}-{}-{unique}",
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

    fn unpack_and_free(res: VibeArborOmpResult) -> (i32, String, String) {
        let code = res.exit_code;
        let out = if res.stdout_utf8.is_null() {
            String::new()
        } else {
            unsafe { CStr::from_ptr(res.stdout_utf8) }
                .to_string_lossy()
                .into_owned()
        };
        let err = if res.stderr_utf8.is_null() {
            String::new()
        } else {
            unsafe { CStr::from_ptr(res.stderr_utf8) }
                .to_string_lossy()
                .into_owned()
        };
        unsafe { vibearbor_omp_result_free(res) };
        (code, out, err)
    }

    #[test]
    fn version_and_null_pointer_safety() {
        let v_ptr = vibearbor_omp_natives_version();
        assert!(!v_ptr.is_null());
        let v = unsafe { CStr::from_ptr(v_ptr) }.to_str().unwrap();
        assert!(v.contains("vibearbor-omp-natives"));

        let (c1, _, e1) =
            unpack_and_free(unsafe { vibearbor_omp_hashline_read(ptr::null(), ptr::null(), 0, 0) });
        assert_eq!(c1, 2);
        assert!(e1.contains("null pointer"));

        let (c2, _, e2) = unpack_and_free(unsafe {
            vibearbor_omp_hashline_apply(ptr::null(), ptr::null(), ptr::null())
        });
        assert_eq!(c2, 2);
        assert!(e2.contains("null pointer"));

        let (c3, _, e3) = unpack_and_free(unsafe {
            vibearbor_omp_unified_diff(ptr::null(), ptr::null(), ptr::null(), ptr::null())
        });
        assert_eq!(c3, 2);
        assert!(e3.contains("null pointer"));

        let (c4, _, e4) = unpack_and_free(unsafe {
            vibearbor_omp_workspace_search(ptr::null(), ptr::null(), 0, 10)
        });
        assert_eq!(c4, 2);
        assert!(e4.contains("null pointer"));

        unsafe {
            vibearbor_omp_result_free(VibeArborOmpResult {
                exit_code: 0,
                stdout_utf8: ptr::null_mut(),
                stderr_utf8: ptr::null_mut(),
            });
        }
    }

    #[test]
    fn hashline_read_and_atomic_multi_edit_apply() {
        let tmp = TempDir::new("hashline");
        let file = tmp.path.join("sample.ts");
        fs::write(
            &file,
            "const a = 1;\nconst b = 2;\nconst c = 3;\nconst d = 4;\n",
        )
        .unwrap();

        let root_c = CString::new(tmp.path.to_str().unwrap()).unwrap();
        let rel_c = CString::new("sample.ts").unwrap();

        let (rc, read_out, err) = unpack_and_free(unsafe {
            vibearbor_omp_hashline_read(root_c.as_ptr(), rel_c.as_ptr(), 1, 4)
        });
        assert_eq!(rc, 0, "err={err}");

        let lines: Vec<&str> = read_out.lines().collect();
        assert_eq!(lines.len(), 4);
        assert!(lines[0].starts_with("1#"));
        assert!(lines[0].ends_with("|const a = 1;"));

        let h1 = hashline::line_hash("const a = 1;");
        let h2 = hashline::line_hash("const b = 2;");
        let h3 = hashline::line_hash("const c = 3;");
        let h4 = hashline::line_hash("const d = 4;");

        // Multi-edit: insert_after line 1, replace lines 2..3, delete line 4.
        let edits = serde_json::json!([
            {
                "op": "insert_after",
                "anchor": format!("1#{h1}"),
                "content": "const a2 = 1.5;"
            },
            {
                "op": "replace",
                "anchor": format!("2#{h2}"),
                "end_anchor": format!("3#{h3}"),
                "content": "const bc = 23;"
            },
            {
                "op": "delete",
                "anchor": format!("4#{h4}")
            }
        ])
        .to_string();
        let edits_c = CString::new(edits).unwrap();

        let (rc_apply, diff_out, err_apply) = unpack_and_free(unsafe {
            vibearbor_omp_hashline_apply(root_c.as_ptr(), rel_c.as_ptr(), edits_c.as_ptr())
        });
        assert_eq!(rc_apply, 0, "err={err_apply}");
        assert!(diff_out.contains("--- a/sample.ts"));
        assert!(diff_out.contains("+++ b/sample.ts"));
        assert!(diff_out.contains("@@ "));
        assert!(diff_out.contains("+const a2 = 1.5;"));
        assert!(diff_out.contains("-const b = 2;"));
        assert!(diff_out.contains("+const bc = 23;"));
        assert!(diff_out.contains("-const d = 4;"));

        let updated = fs::read_to_string(&file).unwrap();
        assert_eq!(updated, "const a = 1;\nconst a2 = 1.5;\nconst bc = 23;\n");
    }

    #[test]
    fn stale_hash_rejection_leaves_file_untouched() {
        let tmp = TempDir::new("stale");
        let file = tmp.path.join("app.swift");
        let original = "let x = 1\nlet y = 2\n";
        fs::write(&file, original).unwrap();

        let h1 = hashline::line_hash("let x = 1");
        let bad_hash = if h1 == "000" { "111" } else { "000" };

        let root_c = CString::new(tmp.path.to_str().unwrap()).unwrap();
        let rel_c = CString::new("app.swift").unwrap();
        let edits = serde_json::json!([
            {
                "op": "replace",
                "anchor": format!("1#{h1}"),
                "content": "let x = 99"
            },
            {
                "op": "replace",
                "anchor": format!("2#{bad_hash}"),
                "content": "let y = 88"
            }
        ])
        .to_string();
        let edits_c = CString::new(edits).unwrap();

        let (rc, _, err) = unpack_and_free(unsafe {
            vibearbor_omp_hashline_apply(root_c.as_ptr(), rel_c.as_ptr(), edits_c.as_ptr())
        });
        assert_ne!(rc, 0);
        assert!(err.contains("stale hash mismatch at line 2"));
        assert!(err.contains(&format!("expected #{bad_hash}")));
        assert_eq!(fs::read_to_string(&file).unwrap(), original);
    }

    #[test]
    fn sandbox_blocks_traversal_symlink_escape_and_internal_db() {
        let tmp = TempDir::new("sandbox");
        let wt = tmp
            .path
            .join("VibeArborInternal.noindex")
            .join("worktrees")
            .join("wt1");
        let db = tmp.path.join("VibeArborInternal.noindex").join("db");
        let outside = tmp.path.join("outside.txt");
        fs::create_dir_all(&wt).unwrap();
        fs::create_dir_all(&db).unwrap();
        fs::write(&outside, "outside secret\n").unwrap();
        fs::write(db.join("ssh-keys.json"), "db secret\n").unwrap();

        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(&outside, wt.join("escape_link")).unwrap();
        }

        let root_c = CString::new(wt.to_str().unwrap()).unwrap();
        let trav_c = CString::new("../../../outside.txt").unwrap();
        let db_c = CString::new("../../db/ssh-keys.json").unwrap();

        let (rc_trav, _, err_trav) = unpack_and_free(unsafe {
            vibearbor_omp_hashline_read(root_c.as_ptr(), trav_c.as_ptr(), 0, 0)
        });
        assert_eq!(rc_trav, 1);
        assert!(err_trav.contains("Access denied"));

        let (rc_db, _, err_db) = unpack_and_free(unsafe {
            vibearbor_omp_hashline_read(root_c.as_ptr(), db_c.as_ptr(), 0, 0)
        });
        assert_eq!(rc_db, 1);
        assert!(err_db.contains("Access denied"));

        // Even when rooted at VibeArborInternal.noindex (or parent), db/ is strictly blocked.
        let internal_root_c =
            CString::new(tmp.path.join("VibeArborInternal.noindex").to_str().unwrap()).unwrap();
        let internal_db_rel = CString::new("db/ssh-keys.json").unwrap();
        let (rc_db2, _, err_db2) = unpack_and_free(unsafe {
            vibearbor_omp_hashline_read(internal_root_c.as_ptr(), internal_db_rel.as_ptr(), 0, 0)
        });
        assert_eq!(rc_db2, 1);
        assert!(err_db2.contains("protected internal database directory"));

        #[cfg(unix)]
        {
            let sym_c = CString::new("escape_link").unwrap();
            let (rc_sym, _, err_sym) = unpack_and_free(unsafe {
                vibearbor_omp_hashline_read(root_c.as_ptr(), sym_c.as_ptr(), 0, 0)
            });
            assert_eq!(rc_sym, 1);
            assert!(err_sym.contains("Access denied"));

            // Traversal through a missing directory back into a symlink that escapes root MUST be rejected.
            let nested_escape_c = CString::new("nonexistent/../escape_link/secret.txt").unwrap();
            let (rc_nested, _, err_nested) = unpack_and_free(unsafe {
                vibearbor_omp_hashline_read(root_c.as_ptr(), nested_escape_c.as_ptr(), 0, 0)
            });
            assert_eq!(rc_nested, 1);
            assert!(err_nested.contains("Access denied"));
        }
    }

    #[test]
    fn unified_diff_and_workspace_search_skip_ignored_dirs() {
        let tmp = TempDir::new("search");
        fs::write(tmp.path.join(".gitignore"), "ignored.ts\n").unwrap();
        fs::create_dir_all(tmp.path.join(".git")).unwrap();
        fs::create_dir_all(tmp.path.join("node_modules/pkg")).unwrap();
        fs::create_dir_all(tmp.path.join("src")).unwrap();

        fs::write(tmp.path.join(".git/config"), "target_token\n").unwrap();
        fs::write(tmp.path.join("node_modules/pkg/index.js"), "target_token\n").unwrap();
        fs::write(tmp.path.join("ignored.ts"), "target_token\n").unwrap();
        fs::write(
            tmp.path.join("src/main.ts"),
            "export const hit = 'target_token_123';\n",
        )
        .unwrap();

        let root_c = CString::new(tmp.path.to_str().unwrap()).unwrap();
        let q_lit = CString::new("target_token").unwrap();
        let (rc, out, err) = unpack_and_free(unsafe {
            vibearbor_omp_workspace_search(root_c.as_ptr(), q_lit.as_ptr(), 0, 10)
        });
        assert_eq!(rc, 0, "err={err}");

        let parsed: serde_json::Value = serde_json::from_str(&out).unwrap();
        let arr = parsed.as_array().unwrap();
        assert_eq!(arr.len(), 1);
        assert_eq!(arr[0]["file"], "src/main.ts");
        assert_eq!(arr[0]["line"], 1);
        assert_eq!(
            arr[0]["hash"],
            hashline::line_hash("export const hit = 'target_token_123';")
        );

        let q_re = CString::new(r"target_token_\d+").unwrap();
        let (rc_re, out_re, _) = unpack_and_free(unsafe {
            vibearbor_omp_workspace_search(root_c.as_ptr(), q_re.as_ptr(), 1, 5)
        });
        assert_eq!(rc_re, 0);
        assert!(out_re.contains("src/main.ts"));

        // Unified diff test via C ABI
        let op = CString::new("a.txt").unwrap();
        let np = CString::new("a.txt").unwrap();
        let ot = CString::new("one\ntwo\nthree\n").unwrap();
        let nt = CString::new("one\nTWO\nthree\n").unwrap();
        let (rc_d, d_out, _) = unpack_and_free(unsafe {
            vibearbor_omp_unified_diff(op.as_ptr(), ot.as_ptr(), np.as_ptr(), nt.as_ptr())
        });
        assert_eq!(rc_d, 0);
        assert!(
            d_out.contains("--- a/a.txt\n+++ b/a.txt\n@@ -1,3 +1,3 @@\n one\n-two\n+TWO\n three\n")
        );

        // Large-diff fallback above MAX_DP_CELLS (2500 x 2500 = 6.25M > 4M) completes cleanly.
        let large_old: String = (0..2500).map(|i| format!("old_{i}\n")).collect();
        let large_new: String = (0..2500).map(|i| format!("new_{i}\n")).collect();
        let large_diff = diff::unified_diff("big.txt", &large_old, "big.txt", &large_new);
        assert!(large_diff.contains("@@ -1,2500 +1,2500 @@"));
    }

    #[test]
    fn deterministic_replace_and_insert_after_same_line_regardless_of_json_order() {
        let tmp = TempDir::new("edit-order");
        let file = tmp.path.join("order.txt");
        let initial = "alpha\nbeta\ngamma\n";
        let h2 = hashline::line_hash("beta");

        let root_c = CString::new(tmp.path.to_str().unwrap()).unwrap();
        let rel_c = CString::new("order.txt").unwrap();

        // Order A: replace line 2 then insert_after line 2
        fs::write(&file, initial).unwrap();
        let edits_a = serde_json::json!([
            { "op": "replace", "anchor": format!("2#{h2}"), "content": "BETA" },
            { "op": "insert_after", "anchor": format!("2#{h2}"), "content": "inserted" }
        ])
        .to_string();
        let edits_a_c = CString::new(edits_a).unwrap();
        let (rc_a, _, err_a) = unpack_and_free(unsafe {
            vibearbor_omp_hashline_apply(root_c.as_ptr(), rel_c.as_ptr(), edits_a_c.as_ptr())
        });
        assert_eq!(rc_a, 0, "err_a={err_a}");
        let result_a = fs::read_to_string(&file).unwrap();

        // Order B: insert_after line 2 then replace line 2
        fs::write(&file, initial).unwrap();
        let edits_b = serde_json::json!([
            { "op": "insert_after", "anchor": format!("2#{h2}"), "content": "inserted" },
            { "op": "replace", "anchor": format!("2#{h2}"), "content": "BETA" }
        ])
        .to_string();
        let edits_b_c = CString::new(edits_b).unwrap();
        let (rc_b, _, err_b) = unpack_and_free(unsafe {
            vibearbor_omp_hashline_apply(root_c.as_ptr(), rel_c.as_ptr(), edits_b_c.as_ptr())
        });
        assert_eq!(rc_b, 0, "err_b={err_b}");
        let result_b = fs::read_to_string(&file).unwrap();

        assert_eq!(result_a, "alpha\nBETA\ninserted\ngamma\n");
        assert_eq!(result_a, result_b);
    }

    #[test]
    fn static_scan_for_zero_forbidden_process_apis() {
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
}
