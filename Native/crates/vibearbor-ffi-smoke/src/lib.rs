//! Smoke-test C ABI implementation matching `Native/include/vibearbor_ffi.h`.

mod http;
mod ws;

use std::ffi::{c_char, CStr, CString};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::PathBuf;
use std::ptr;

const RUNTIME_VERSION: &[u8] = b"vibearbor-smoke-runtime 0.1.0 (ABI slot for Bun 1.5.0 JITless)\0";
const RUNTIME_VERSION_LINE: &str =
    "vibearbor-smoke-runtime 0.1.0 (ABI slot for Bun 1.5.0 JITless)\n";

/// C-compatible command execution result matching `VibeArborCommandResult`.
#[repr(C)]
pub struct VibeArborCommandResult {
    pub exit_code: i32,
    pub stdout_utf8: *mut c_char,
    pub stderr_utf8: *mut c_char,
}

fn into_c_string_ptr(s: &str) -> *mut c_char {
    let sanitized: String = if s.contains('\0') {
        s.replace('\0', "")
    } else {
        s.to_owned()
    };
    match CString::new(sanitized) {
        Ok(cstr) => cstr.into_raw(),
        Err(_) => ptr::null_mut(),
    }
}

fn make_result(exit_code: i32, stdout: &str, stderr: &str) -> VibeArborCommandResult {
    VibeArborCommandResult {
        exit_code,
        stdout_utf8: into_c_string_ptr(stdout),
        stderr_utf8: into_c_string_ptr(stderr),
    }
}

/// Returns a static NUL-terminated runtime version string.
#[no_mangle]
pub extern "C" fn vibearbor_runtime_version() -> *const c_char {
    RUNTIME_VERSION.as_ptr().cast()
}

/// Starts (or restarts) the smoke-runtime HTTP + WebSocket loopback server.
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

/// Stops any running smoke-runtime HTTP/WebSocket server and joins its threads.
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
            return make_result(
                127,
                "",
                "vibearbor-smoke-runtime: missing command arguments (supported: --version, echo, eval)\n",
            );
        }

        // Validate optional cwd pointer safely without failing if unused.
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
                return make_result(
                    127,
                    "",
                    "vibearbor-smoke-runtime: null argument pointer in argv\n",
                );
            }
            // SAFETY: Caller guarantees non-null `argv[i]` is NUL-terminated.
            let arg = unsafe { CStr::from_ptr(ptr) }
                .to_string_lossy()
                .into_owned();
            args.push(arg);
        }

        let Some(cmd) = args.first().map(String::as_str) else {
            return make_result(
                127,
                "",
                "vibearbor-smoke-runtime: missing command arguments (supported: --version, echo, eval)\n",
            );
        };

        match cmd {
            "--version" => make_result(0, RUNTIME_VERSION_LINE, ""),
            "echo" => {
                let mut out = args[1..].join(" ");
                out.push('\n');
                make_result(0, &out, "")
            }
            "eval" => {
                let expr = args[1..].join(" ");
                if expr.trim().is_empty() {
                    make_result(1, "", "vibearbor-smoke-runtime eval: missing expression\n")
                } else {
                    let out = format!("[smoke-runtime eval] {expr}\n");
                    make_result(0, &out, "")
                }
            }
            other => {
                let err = format!(
                    "vibearbor-smoke-runtime: unknown command '{other}' (supported: --version, echo, eval)\n"
                );
                make_result(127, "", &err)
            }
        }
    }));

    result.unwrap_or_else(|_| make_result(1, "", "vibearbor-smoke-runtime: internal error\n"))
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
            // SAFETY: Allocated by `CString::into_raw` in `vibearbor_runtime_exec`.
            unsafe {
                let _ = CString::from_raw(result.stdout_utf8);
            }
        }
        if !result.stderr_utf8.is_null() {
            // SAFETY: Allocated by `CString::into_raw` in `vibearbor_runtime_exec`.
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
    use std::io::{Read, Write};
    use std::net::TcpStream;
    use std::sync::atomic::AtomicBool;
    use std::sync::Mutex;
    use std::time::{Duration, Instant};

    static TEST_SERVER_MUTEX: Mutex<()> = Mutex::new(());

    fn read_http_response(stream: &mut TcpStream) -> String {
        let mut buf = Vec::new();
        let _ = stream.read_to_end(&mut buf);
        String::from_utf8_lossy(&buf).into_owned()
    }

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
        stream.write_all(&frame).expect("write ws frame");
        stream.flush().expect("flush ws frame");
    }

    fn connect_ws_hmr(port: u16) -> TcpStream {
        let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
        stream
            .set_read_timeout(Some(Duration::from_secs(2)))
            .unwrap();

        let upgrade_req = format!(
            "GET /hmr HTTP/1.1\r\n\
             Host: 127.0.0.1:{port}\r\n\
             Upgrade: websocket\r\n\
             Connection: Upgrade\r\n\
             Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\
             Sec-WebSocket-Version: 13\r\n\
             \r\n"
        );
        stream.write_all(upgrade_req.as_bytes()).unwrap();
        stream.flush().unwrap();

        let mut raw_headers = Vec::new();
        let mut byte = [0u8; 1];
        loop {
            stream.read_exact(&mut byte).unwrap();
            raw_headers.push(byte[0]);
            if raw_headers.ends_with(b"\r\n\r\n") {
                break;
            }
        }
        let header_str = String::from_utf8(raw_headers).unwrap();
        assert!(header_str.starts_with("HTTP/1.1 101 Switching Protocols\r\n"));
        assert!(header_str.contains("Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n"));

        let stop = AtomicBool::new(false);
        let welcome = ws::read_frame(&mut stream, &stop, false).unwrap();
        assert_eq!(welcome.opcode, 0x1);
        assert_eq!(
            String::from_utf8(welcome.payload).unwrap(),
            r#"{"type":"hmr-ready","runtime":"vibearbor-smoke-runtime"}"#
        );

        stream
    }

    #[test]
    fn version_string_matches_abi_contract() {
        let ptr = vibearbor_runtime_version();
        assert!(!ptr.is_null());
        let version = unsafe { CStr::from_ptr(ptr) }
            .to_str()
            .expect("valid UTF-8");
        assert_eq!(
            version,
            "vibearbor-smoke-runtime 0.1.0 (ABI slot for Bun 1.5.0 JITless)"
        );
    }

    #[test]
    fn exec_commands_and_null_safety() {
        // --version
        let v_arg = CString::new("--version").unwrap();
        let argv_v = [v_arg.as_ptr()];
        let res = unsafe { vibearbor_runtime_exec(1, argv_v.as_ptr(), ptr::null()) };
        assert_eq!(res.exit_code, 0);
        let out = unsafe { CStr::from_ptr(res.stdout_utf8) }.to_str().unwrap();
        assert_eq!(
            out,
            "vibearbor-smoke-runtime 0.1.0 (ABI slot for Bun 1.5.0 JITless)\n"
        );
        unsafe { vibearbor_command_result_free(res) };

        // echo
        let e0 = CString::new("echo").unwrap();
        let e1 = CString::new("hello").unwrap();
        let e2 = CString::new("vibearbor").unwrap();
        let argv_e = [e0.as_ptr(), e1.as_ptr(), e2.as_ptr()];
        let res = unsafe { vibearbor_runtime_exec(3, argv_e.as_ptr(), ptr::null()) };
        assert_eq!(res.exit_code, 0);
        let out = unsafe { CStr::from_ptr(res.stdout_utf8) }.to_str().unwrap();
        assert_eq!(out, "hello vibearbor\n");
        unsafe { vibearbor_command_result_free(res) };

        // eval
        let ev0 = CString::new("eval").unwrap();
        let ev1 = CString::new("1 + 2").unwrap();
        let cwd = CString::new("/tmp").unwrap();
        let argv_ev = [ev0.as_ptr(), ev1.as_ptr()];
        let res = unsafe { vibearbor_runtime_exec(2, argv_ev.as_ptr(), cwd.as_ptr()) };
        assert_eq!(res.exit_code, 0);
        let out = unsafe { CStr::from_ptr(res.stdout_utf8) }.to_str().unwrap();
        assert!(out.contains("smoke-runtime"));
        assert!(out.contains("1 + 2"));
        unsafe { vibearbor_command_result_free(res) };

        // unknown command -> exit 127
        let u0 = CString::new("not-a-cmd").unwrap();
        let argv_u = [u0.as_ptr()];
        let res = unsafe { vibearbor_runtime_exec(1, argv_u.as_ptr(), ptr::null()) };
        assert_eq!(res.exit_code, 127);
        let err = unsafe { CStr::from_ptr(res.stderr_utf8) }.to_str().unwrap();
        assert!(err.contains("unknown command"));
        unsafe { vibearbor_command_result_free(res) };

        // null argv / zero or negative argc safety
        let res = unsafe { vibearbor_runtime_exec(0, ptr::null(), ptr::null()) };
        assert_eq!(res.exit_code, 127);
        unsafe { vibearbor_command_result_free(res) };

        let res = unsafe { vibearbor_runtime_exec(-5, ptr::null(), ptr::null()) };
        assert_eq!(res.exit_code, 127);
        unsafe { vibearbor_command_result_free(res) };

        // freeing null pointers must not crash
        unsafe {
            vibearbor_command_result_free(VibeArborCommandResult {
                exit_code: 0,
                stdout_utf8: ptr::null_mut(),
                stderr_utf8: ptr::null_mut(),
            });
        }
    }

    #[test]
    fn exec_rejects_null_entry_in_argv_without_shifting() {
        let e0 = CString::new("echo").unwrap();
        let e2 = CString::new("world").unwrap();
        let argv_with_null = [e0.as_ptr(), ptr::null(), e2.as_ptr()];

        let res = unsafe { vibearbor_runtime_exec(3, argv_with_null.as_ptr(), ptr::null()) };
        assert_eq!(res.exit_code, 127);
        let stdout = unsafe { CStr::from_ptr(res.stdout_utf8) }.to_str().unwrap();
        let stderr = unsafe { CStr::from_ptr(res.stderr_utf8) }.to_str().unwrap();
        assert_eq!(stdout, "");
        assert!(stderr.contains("null argument pointer in argv"));
        unsafe { vibearbor_command_result_free(res) };

        let argv_leading_null = [ptr::null(), e0.as_ptr()];
        let res = unsafe { vibearbor_runtime_exec(2, argv_leading_null.as_ptr(), ptr::null()) };
        assert_eq!(res.exit_code, 127);
        let stderr = unsafe { CStr::from_ptr(res.stderr_utf8) }.to_str().unwrap();
        assert!(stderr.contains("null argument pointer in argv"));
        unsafe { vibearbor_command_result_free(res) };
    }

    #[test]
    fn http_endpoints_and_custom_root_dir() {
        let _guard = TEST_SERVER_MUTEX.lock().unwrap();

        let mut bound_port: u16 = 0;
        let rc = unsafe {
            vibearbor_runtime_start_http_server(0, ptr::null(), 0, &mut bound_port as *mut u16)
        };
        assert_eq!(rc, 0);
        assert_ne!(bound_port, 0);

        // GET / -> built-in diagnostic page
        let mut s_root = TcpStream::connect(("127.0.0.1", bound_port)).unwrap();
        s_root
            .write_all(b"GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
            .unwrap();
        let resp_root = read_http_response(&mut s_root);
        assert!(resp_root.starts_with("HTTP/1.1 200 OK\r\n"));
        assert!(resp_root.contains("VibeArbor Smoke Runtime"));
        assert!(resp_root.contains("/hmr"));

        // GET /health -> 200 JSON
        let mut s_health = TcpStream::connect(("127.0.0.1", bound_port)).unwrap();
        s_health
            .write_all(b"GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n")
            .unwrap();
        let resp_health = read_http_response(&mut s_health);
        assert!(resp_health.starts_with("HTTP/1.1 200 OK\r\n"));
        let expected_json =
            format!(r#"{{"status":"ok","runtime":"vibearbor-smoke-runtime","port":{bound_port}}}"#);
        assert!(resp_health.ends_with(&expected_json));

        // GET /missing -> 404
        let mut s_404 = TcpStream::connect(("127.0.0.1", bound_port)).unwrap();
        s_404
            .write_all(b"GET /missing HTTP/1.1\r\nHost: localhost\r\n\r\n")
            .unwrap();
        let resp_404 = read_http_response(&mut s_404);
        assert!(resp_404.starts_with("HTTP/1.1 404 Not Found\r\n"));

        // Traversal root_dir rejected cleanly
        let bad_root = CString::new("/tmp/../etc").unwrap();
        let rc_bad = unsafe {
            vibearbor_runtime_start_http_server(0, bad_root.as_ptr(), 0, &mut bound_port)
        };
        assert_ne!(rc_bad, 0);

        // Custom root_dir/index.html served safely
        let temp_dir =
            std::env::temp_dir().join(format!("vibearbor-smoke-test-{}", std::process::id()));
        let _ = fs::create_dir_all(&temp_dir);
        fs::write(
            temp_dir.join("index.html"),
            b"<html><body>custom-index</body></html>",
        )
        .unwrap();

        let root_cstr = CString::new(temp_dir.to_str().unwrap()).unwrap();
        let mut custom_port: u16 = 0;
        let rc_custom = unsafe {
            vibearbor_runtime_start_http_server(0, root_cstr.as_ptr(), 0, &mut custom_port)
        };
        assert_eq!(rc_custom, 0);
        assert_ne!(custom_port, 0);

        let mut s_custom = TcpStream::connect(("127.0.0.1", custom_port)).unwrap();
        s_custom
            .write_all(b"GET /index.html HTTP/1.1\r\nHost: localhost\r\n\r\n")
            .unwrap();
        let resp_custom = read_http_response(&mut s_custom);
        assert!(resp_custom.starts_with("HTTP/1.1 200 OK\r\n"));
        assert!(resp_custom.ends_with("<html><body>custom-index</body></html>"));

        vibearbor_runtime_stop_http_server();
        let _ = fs::remove_dir_all(&temp_dir);
    }

    #[test]
    fn http_rejects_oversized_header_line() {
        let _guard = TEST_SERVER_MUTEX.lock().unwrap();

        let mut bound_port: u16 = 0;
        let rc = unsafe {
            vibearbor_runtime_start_http_server(0, ptr::null(), 0, &mut bound_port as *mut u16)
        };
        assert_eq!(rc, 0);

        let mut stream = TcpStream::connect(("127.0.0.1", bound_port)).unwrap();
        stream
            .set_read_timeout(Some(Duration::from_secs(2)))
            .unwrap();

        let oversized_value = "a".repeat(9000);
        let req = format!("GET / HTTP/1.1\r\nX-Oversized: {oversized_value}\r\n\r\n");
        let _ = stream.write_all(req.as_bytes());
        let resp = read_http_response(&mut stream);
        assert!(
            resp.starts_with("HTTP/1.1 431 Request Header Fields Too Large\r\n"),
            "unexpected response: {resp}"
        );

        vibearbor_runtime_stop_http_server();
    }

    #[test]
    fn websocket_hmr_handshake_and_round_trip() {
        let _guard = TEST_SERVER_MUTEX.lock().unwrap();

        let mut bound_port: u16 = 0;
        let rc = unsafe {
            vibearbor_runtime_start_http_server(0, ptr::null(), 0, &mut bound_port as *mut u16)
        };
        assert_eq!(rc, 0);

        let mut stream = connect_ws_hmr(bound_port);
        let stop = AtomicBool::new(false);

        // ping -> pong
        send_masked_ws_frame(&mut stream, 0x1, b"ping");
        let pong_txt = ws::read_frame(&mut stream, &stop, false).unwrap();
        assert_eq!(pong_txt.opcode, 0x1);
        assert_eq!(pong_txt.payload, b"pong");

        // hmr-trigger -> {"type":"hmr-reload","ts":...}
        send_masked_ws_frame(&mut stream, 0x1, b"hmr-trigger");
        let reload = ws::read_frame(&mut stream, &stop, false).unwrap();
        assert_eq!(reload.opcode, 0x1);
        let reload_str = String::from_utf8(reload.payload).unwrap();
        assert!(reload_str.starts_with(r#"{"type":"hmr-reload","ts":"#));

        // RFC 6455 Ping (0x9) -> Pong (0xA)
        send_masked_ws_frame(&mut stream, 0x9, b"hb");
        let pong_ctl = ws::read_frame(&mut stream, &stop, false).unwrap();
        assert_eq!(pong_ctl.opcode, 0xA);
        assert_eq!(pong_ctl.payload, b"hb");

        // Close (0x8) -> Close (0x8)
        send_masked_ws_frame(&mut stream, 0x8, &1000u16.to_be_bytes());
        let close_ctl = ws::read_frame(&mut stream, &stop, false).unwrap();
        assert_eq!(close_ctl.opcode, 0x8);

        drop(stream);
        vibearbor_runtime_stop_http_server();
    }

    #[test]
    fn websocket_rejects_unmasked_and_oversized_ping_with_1002() {
        let _guard = TEST_SERVER_MUTEX.lock().unwrap();

        let mut bound_port: u16 = 0;
        let rc = unsafe {
            vibearbor_runtime_start_http_server(0, ptr::null(), 0, &mut bound_port as *mut u16)
        };
        assert_eq!(rc, 0);

        let stop = AtomicBool::new(false);

        // 1. Unmasked client text frame -> server closes with 1002
        let mut s1 = connect_ws_hmr(bound_port);
        s1.write_all(&[0x81, 0x04, b'p', b'i', b'n', b'g']).unwrap();
        s1.flush().unwrap();
        let close1 = ws::read_frame(&mut s1, &stop, false).unwrap();
        assert_eq!(close1.opcode, 0x8);
        assert_eq!(close1.payload, 1002u16.to_be_bytes());
        drop(s1);

        // 2. Oversized Ping frame (126 bytes, masked) -> server closes with 1002
        let mut s2 = connect_ws_hmr(bound_port);
        let mask = [0xAAu8, 0xBB, 0xCC, 0xDD];
        let mut big_ping = vec![0x89, 0x80 | 126, 0x00, 0x7E];
        big_ping.extend_from_slice(&mask);
        for i in 0..126 {
            big_ping.push((b'x') ^ mask[i % 4]);
        }
        s2.write_all(&big_ping).unwrap();
        s2.flush().unwrap();
        let close2 = ws::read_frame(&mut s2, &stop, false).unwrap();
        assert_eq!(close2.opcode, 0x8);
        assert_eq!(close2.payload, 1002u16.to_be_bytes());
        drop(s2);

        vibearbor_runtime_stop_http_server();
    }

    #[test]
    fn rapid_start_stop_cycles_and_slow_client_shutdown_promptly() {
        let _guard = TEST_SERVER_MUTEX.lock().unwrap();
        let start = Instant::now();

        for _ in 0..10 {
            let mut bound_port: u16 = 0;
            let rc = unsafe {
                vibearbor_runtime_start_http_server(0, ptr::null(), 0, &mut bound_port as *mut u16)
            };
            assert_eq!(rc, 0);
            assert_ne!(bound_port, 0);

            // Connect a slow client that sends nothing; stop must still complete promptly.
            let _slow_client = TcpStream::connect(("127.0.0.1", bound_port)).unwrap();
            vibearbor_runtime_stop_http_server();
        }

        assert!(
            start.elapsed() < Duration::from_secs(3),
            "start/stop cycles took too long: {:?}",
            start.elapsed()
        );
    }
}
