//! Pure-Rust HTTP/1.1 Keep-Alive + WebSocket (`/hmr` & `/__vibearbor_hmr`) server
//! with wakeup-on-stop, 64 concurrent connections, slowloris & 16 MiB body caps,
//! DNS-rebinding `Host` protection, path-containment hardening, and Vite/Bun dev dispatch.

use std::collections::BTreeMap;
use std::ffi::{c_char, c_void, CStr, CString, OsStr};
use std::fs;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use crate::vite_server::{self, DevServerConfig, ViteServerState};
use crate::watcher::WatcherHandle;
use crate::ws;

const MAX_HEADER_LINES: usize = 64;
const MAX_LINE_BYTES: usize = 8192;
const MAX_CONCURRENT_CONNECTIONS: usize = 64;
const MAX_BODY_BYTES: usize = 16 * 1024 * 1024; // 16 MiB
const MAX_KEEPALIVE_REQUESTS: usize = 100;
const HTTP_READ_DEADLINE: Duration = Duration::from_secs(5);
const KEEPALIVE_IDLE_TIMEOUT: Duration = Duration::from_secs(15);

pub type DynamicRequestFn =
    unsafe extern "C" fn(cb_ctx: *mut c_void, request_json: *const c_char) -> *mut c_char;
pub type MemoryFreeFn = unsafe extern "C" fn(ptr: *mut c_void);

/// Thread-safe bridge to the host (`Swift`) dynamic request callback.
pub struct DynamicCallbackBridge {
    dynamic_cb: DynamicRequestFn,
    free_cb: Option<MemoryFreeFn>,
    cb_ctx: usize,
}

impl DynamicCallbackBridge {
    pub fn new(
        dynamic_cb: DynamicRequestFn,
        free_cb: Option<MemoryFreeFn>,
        cb_ctx: *mut c_void,
    ) -> Self {
        Self {
            dynamic_cb,
            free_cb,
            cb_ctx: cb_ctx as usize,
        }
    }

    pub fn invoke(&self, request_json: &str) -> Option<String> {
        let sanitized = if request_json.contains('\0') {
            request_json.replace('\0', "")
        } else {
            request_json.to_owned()
        };
        let cstr = CString::new(sanitized).ok()?;
        // SAFETY: Host registered thread-safe callback + ctx for the server lifetime.
        let resp_ptr = unsafe { (self.dynamic_cb)(self.cb_ctx as *mut c_void, cstr.as_ptr()) };
        if resp_ptr.is_null() {
            return None;
        }
        // SAFETY: Callback guarantees `resp_ptr` is NUL-terminated UTF-8 when non-null.
        let out = unsafe { CStr::from_ptr(resp_ptr) }
            .to_string_lossy()
            .into_owned();
        if let Some(free) = self.free_cb {
            // SAFETY: Host owns `resp_ptr` and expects `free_cb` to release it.
            unsafe { free(resp_ptr.cast()) };
        }
        Some(out)
    }
}

pub struct HttpRequestData {
    pub method: String,
    pub path: String,
    pub query: String,
    pub headers: BTreeMap<String, String>,
    pub body: Vec<u8>,
}

pub struct HttpResponseData {
    pub status_line: String,
    pub content_type: String,
    pub extra_headers: Vec<(String, String)>,
    pub body: Vec<u8>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StartError {
    InvalidRootDir = -2,
    BindFailed = -3,
    LocalAddrFailed = -4,
}

enum ServerMode {
    Smoke {
        bound_port: u16,
        root_dir: Option<PathBuf>,
    },
    Dev(Arc<ViteServerState>),
}

struct ServerHandle {
    bound_port: u16,
    stop_flag: Arc<AtomicBool>,
    accept_thread: Option<JoinHandle<()>>,
    worker_threads: Arc<Mutex<Vec<JoinHandle<()>>>>,
    watcher: Option<WatcherHandle>,
    active_root: Option<PathBuf>,
}

impl ServerHandle {
    fn shutdown(mut self) {
        if let Some(watcher) = self.watcher.take() {
            watcher.stop();
        }

        self.stop_flag.store(true, Ordering::Release);

        // Wake blocking `TcpListener::accept()` immediately via loopback connect.
        let wakeup_addr = SocketAddr::from(([127, 0, 0, 1], self.bound_port));
        let _ = TcpStream::connect_timeout(&wakeup_addr, Duration::from_millis(150));

        if let Some(handle) = self.accept_thread.take() {
            let _ = handle.join();
        }

        let mut workers = self
            .worker_threads
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        for worker in workers.drain(..) {
            let _ = worker.join();
        }
    }
}

static SERVER_REGISTRY: OnceLock<Mutex<BTreeMap<u16, ServerHandle>>> = OnceLock::new();

fn server_registry() -> &'static Mutex<BTreeMap<u16, ServerHandle>> {
    SERVER_REGISTRY.get_or_init(|| Mutex::new(BTreeMap::new()))
}

struct ActiveConnectionGuard(Arc<AtomicUsize>);

impl Drop for ActiveConnectionGuard {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::AcqRel);
    }
}

/// Stops all active HTTP/dev servers and their watchers, waiting cleanly for threads to exit.
pub fn stop_server() {
    let handles: Vec<ServerHandle> = {
        let mut reg = server_registry().lock().unwrap_or_else(|e| e.into_inner());
        let keys: Vec<u16> = reg.keys().copied().collect();
        keys.into_iter().filter_map(|k| reg.remove(&k)).collect()
    };
    for handle in handles {
        handle.shutdown();
    }
}

/// Stops the HTTP/dev server bound on `port` (if any) and joins its threads.
pub fn stop_server_on_port(port: u16) {
    let handle = {
        let mut reg = server_registry().lock().unwrap_or_else(|e| e.into_inner());
        reg.remove(&port)
    };
    if let Some(handle) = handle {
        handle.shutdown();
    }
}

/// Pauses or resumes the active stat-poll file watcher across all running servers.
pub fn set_watcher_paused(paused: bool) {
    let reg = server_registry().lock().unwrap_or_else(|e| e.into_inner());
    for handle in reg.values() {
        if let Some(watcher) = &handle.watcher {
            watcher.set_paused(paused);
        }
    }
}

/// Invalidates cached module transforms for the given `paths_json` JSON array across all servers.
pub fn notify_files_changed(paths_json: &str) {
    let Ok(paths) = serde_json::from_str::<Vec<String>>(paths_json) else {
        return;
    };
    let roots: Vec<Option<PathBuf>> = {
        let reg = server_registry().lock().unwrap_or_else(|e| e.into_inner());
        reg.values().map(|h| h.active_root.clone()).collect()
    };
    if roots.is_empty() {
        vite_server::invalidate_paths(&paths, None);
    } else {
        for root in roots {
            vite_server::invalidate_paths(&paths, root.as_deref());
        }
    }
}

/// Invalidates cached module transforms for `paths_json` relative to the server on `port`.
pub fn notify_files_changed_on_port(port: u16, paths_json: &str) {
    let Ok(paths) = serde_json::from_str::<Vec<String>>(paths_json) else {
        return;
    };
    let active_root = {
        let reg = server_registry().lock().unwrap_or_else(|e| e.into_inner());
        reg.get(&port).and_then(|h| h.active_root.clone())
    };
    vite_server::invalidate_paths(&paths, active_root.as_deref());
}

/// Starts (or restarts) the M0 backward-compatible HTTP + `/hmr` WebSocket server.
pub fn start_server(
    requested_port: u16,
    root_dir: Option<PathBuf>,
    allow_lan: bool,
) -> Result<u16, StartError> {
    stop_server();

    let sanitized_root = match root_dir {
        Some(path) if !path.as_os_str().is_empty() => {
            if path.components().any(|c| matches!(c, Component::ParentDir)) {
                return Err(StartError::InvalidRootDir);
            }
            Some(path)
        }
        _ => None,
    };

    let mut reg = server_registry().lock().unwrap_or_else(|e| e.into_inner());
    let (listener, bound_port) = bind_listener(requested_port, allow_lan)?;
    let stop_flag = Arc::new(AtomicBool::new(false));
    let worker_threads: Arc<Mutex<Vec<JoinHandle<()>>>> = Arc::new(Mutex::new(Vec::new()));
    let active_connections = Arc::new(AtomicUsize::new(0));

    let mode = Arc::new(ServerMode::Smoke {
        bound_port,
        root_dir: sanitized_root.clone(),
    });

    let accept_stop = Arc::clone(&stop_flag);
    let accept_workers = Arc::clone(&worker_threads);
    let accept_active = Arc::clone(&active_connections);

    let accept_thread = thread::spawn(move || {
        accept_loop(
            listener,
            bound_port,
            allow_lan,
            mode,
            accept_stop,
            accept_workers,
            accept_active,
        );
    });

    reg.insert(
        bound_port,
        ServerHandle {
            bound_port,
            stop_flag,
            accept_thread: Some(accept_thread),
            worker_threads,
            watcher: None,
            active_root: sanitized_root,
        },
    );

    Ok(bound_port)
}

/// Starts (or restarts) the Vite/Bun dev HTTP/1.1 Keep-Alive + `/__vibearbor_hmr` server.
pub fn start_dev_server(
    config_json: &str,
    dynamic_cb: Option<DynamicRequestFn>,
    free_cb: Option<MemoryFreeFn>,
    cb_ctx: *mut c_void,
) -> Result<u16, String> {
    if dynamic_cb.is_some() && free_cb.is_none() {
        return Err("free_cb must be provided when dynamic_cb is set".to_string());
    }

    let config: DevServerConfig =
        serde_json::from_str(config_json).map_err(|e| format!("invalid config_json: {e}"))?;

    if config.replace_existing {
        stop_server();
    }

    let mut reg = server_registry().lock().unwrap_or_else(|e| e.into_inner());

    let (listener, bound_port) = if config.auto_increment_port && config.port > 0 {
        let mut bound = None;
        let max_port = config.port.saturating_add(99);
        for candidate in config.port..=max_port {
            if reg.contains_key(&candidate) {
                continue;
            }
            match bind_listener_with_kind(candidate, config.allow_lan) {
                Ok(pair) => {
                    bound = Some(pair);
                    break;
                }
                Err((StartError::BindFailed, _)) => continue,
                Err((err, _)) => {
                    return Err(format!("failed to bind port {candidate}: {err:?}"));
                }
            }
        }
        match bound {
            Some(pair) => pair,
            None => bind_listener(0, config.allow_lan)
                .map_err(|e| format!("failed to bind fallback ephemeral port: {e:?}"))?,
        }
    } else {
        if config.port > 0 && reg.contains_key(&config.port) {
            return Err(format!("port {} is already in use", config.port));
        }
        bind_listener(config.port, config.allow_lan)
            .map_err(|e| format!("failed to bind port {}: {e:?}", config.port))?
    };

    let callback = dynamic_cb.map(|cb| Arc::new(DynamicCallbackBridge::new(cb, free_cb, cb_ctx)));
    let vite_state = Arc::new(ViteServerState::from_config(
        &config,
        bound_port,
        callback.clone(),
    )?);
    let canon_root = vite_state.canon_root.clone();

    let should_watch = config
        .watch
        .unwrap_or_else(|| config.mode.eq_ignore_ascii_case("vite"));
    let watcher = if should_watch {
        let cb_clone = callback.clone();
        let watch_root = canon_root.clone();
        Some(WatcherHandle::start(
            canon_root.clone(),
            config.watch_interval_ms,
            config.watcher_paused,
            move |changed_paths| {
                vite_server::invalidate_paths(changed_paths, Some(&watch_root));
                if let Some(cb) = &cb_clone {
                    let msg = serde_json::json!({
                        "kind": "files_changed",
                        "paths": changed_paths,
                    })
                    .to_string();
                    let _ = cb.invoke(&msg);
                }
            },
        ))
    } else {
        None
    };

    let stop_flag = Arc::new(AtomicBool::new(false));
    let worker_threads: Arc<Mutex<Vec<JoinHandle<()>>>> = Arc::new(Mutex::new(Vec::new()));
    let active_connections = Arc::new(AtomicUsize::new(0));
    let mode = Arc::new(ServerMode::Dev(vite_state));

    let accept_stop = Arc::clone(&stop_flag);
    let accept_workers = Arc::clone(&worker_threads);
    let accept_active = Arc::clone(&active_connections);
    let allow_lan = config.allow_lan;

    let accept_thread = thread::spawn(move || {
        accept_loop(
            listener,
            bound_port,
            allow_lan,
            mode,
            accept_stop,
            accept_workers,
            accept_active,
        );
    });

    reg.insert(
        bound_port,
        ServerHandle {
            bound_port,
            stop_flag,
            accept_thread: Some(accept_thread),
            worker_threads,
            watcher,
            active_root: Some(canon_root),
        },
    );

    Ok(bound_port)
}

fn bind_listener(requested_port: u16, allow_lan: bool) -> Result<(TcpListener, u16), StartError> {
    bind_listener_with_kind(requested_port, allow_lan).map_err(|(err, _)| err)
}

fn bind_listener_with_kind(
    requested_port: u16,
    allow_lan: bool,
) -> Result<(TcpListener, u16), (StartError, Option<io::ErrorKind>)> {
    let bind_ip = if allow_lan {
        [0, 0, 0, 0]
    } else {
        [127, 0, 0, 1]
    };
    let bind_addr = SocketAddr::from((bind_ip, requested_port));
    let listener = TcpListener::bind(bind_addr).map_err(|e| (StartError::BindFailed, Some(e.kind())))?;
    listener
        .set_nonblocking(false)
        .map_err(|e| (StartError::BindFailed, Some(e.kind())))?;
    let bound_port = listener
        .local_addr()
        .map_err(|e| (StartError::LocalAddrFailed, Some(e.kind())))?
        .port();
    Ok((listener, bound_port))
}

fn accept_loop(
    listener: TcpListener,
    bound_port: u16,
    allow_lan: bool,
    mode: Arc<ServerMode>,
    stop_flag: Arc<AtomicBool>,
    worker_threads: Arc<Mutex<Vec<JoinHandle<()>>>>,
    active_connections: Arc<AtomicUsize>,
) {
    while !stop_flag.load(Ordering::Acquire) {
        match listener.accept() {
            Ok((mut stream, _peer)) => {
                if stop_flag.load(Ordering::Acquire) {
                    break;
                }
                let _ = stream.set_nonblocking(false);

                let current = active_connections.load(Ordering::Acquire);
                if current >= MAX_CONCURRENT_CONNECTIONS {
                    let _ = stream.set_write_timeout(Some(Duration::from_millis(200)));
                    write_simple_response(
                        &mut stream,
                        "503 Service Unavailable",
                        "text/plain; charset=utf-8",
                        b"Too many concurrent connections\n",
                        false,
                        false,
                    );
                    continue;
                }

                active_connections.fetch_add(1, Ordering::AcqRel);
                let guard = ActiveConnectionGuard(Arc::clone(&active_connections));
                let conn_stop = Arc::clone(&stop_flag);
                let conn_mode = Arc::clone(&mode);

                let worker = thread::spawn(move || {
                    let _conn_guard = guard;
                    handle_connection(stream, bound_port, allow_lan, &conn_mode, &conn_stop);
                });

                let mut list = worker_threads.lock().unwrap_or_else(|e| e.into_inner());
                list.retain(|h| !h.is_finished());
                list.push(worker);
            }
            Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
            Err(_) => {
                if stop_flag.load(Ordering::Acquire) {
                    break;
                }
                thread::sleep(Duration::from_millis(10));
            }
        }
    }
}

struct ParsedHttpRequest {
    method: String,
    version: String,
    raw_path: String,
    decoded_path: String,
    query: String,
    headers: BTreeMap<String, String>,
    body: Vec<u8>,
    upgrade_websocket: bool,
    sec_websocket_key: Option<String>,
    connection_close: bool,
    connection_keep_alive: bool,
}

#[derive(Debug, PartialEq, Eq)]
enum HttpReadError {
    Stopped,
    IdleExpired,
    TimedOut,
    LineTooLong,
    TooManyHeaders,
    PayloadTooLarge,
    NotImplemented,
    Malformed,
    Io,
}

fn read_line_stoppable(
    reader: &mut BufReader<&TcpStream>,
    stop_flag: &AtomicBool,
    deadline: Instant,
    idle_on_empty: bool,
) -> Result<Option<String>, HttpReadError> {
    let mut line = Vec::new();
    loop {
        if stop_flag.load(Ordering::Acquire) {
            return Err(HttpReadError::Stopped);
        }
        if Instant::now() >= deadline {
            if idle_on_empty && line.is_empty() {
                return Err(HttpReadError::IdleExpired);
            }
            return Err(HttpReadError::TimedOut);
        }
        match reader.fill_buf() {
            Ok([]) => {
                if line.is_empty() {
                    return Ok(None);
                }
                return Err(HttpReadError::Malformed);
            }
            Ok(available) => {
                if let Some(pos) = available.iter().position(|&b| b == b'\n') {
                    let take_len = pos + 1;
                    if line.len() + take_len > MAX_LINE_BYTES {
                        return Err(HttpReadError::LineTooLong);
                    }
                    line.extend_from_slice(&available[..take_len]);
                    reader.consume(take_len);
                    let decoded = String::from_utf8(line).map_err(|_| HttpReadError::Malformed)?;
                    return Ok(Some(decoded));
                } else {
                    let avail_len = available.len();
                    if line.len() + avail_len > MAX_LINE_BYTES {
                        return Err(HttpReadError::LineTooLong);
                    }
                    line.extend_from_slice(available);
                    reader.consume(avail_len);
                }
            }
            Err(err)
                if err.kind() == io::ErrorKind::WouldBlock
                    || err.kind() == io::ErrorKind::TimedOut
                    || err.kind() == io::ErrorKind::Interrupted =>
            {
                continue;
            }
            Err(_) => return Err(HttpReadError::Io),
        }
    }
}

fn read_exact_from_bufreader(
    reader: &mut BufReader<&TcpStream>,
    len: usize,
    stop_flag: &AtomicBool,
    deadline: Instant,
) -> Result<Vec<u8>, HttpReadError> {
    let mut buf = vec![0u8; len];
    let mut offset = 0usize;
    while offset < len {
        if stop_flag.load(Ordering::Acquire) {
            return Err(HttpReadError::Stopped);
        }
        if Instant::now() >= deadline {
            return Err(HttpReadError::TimedOut);
        }
        match reader.read(&mut buf[offset..]) {
            Ok(0) => return Err(HttpReadError::Malformed),
            Ok(n) => offset += n,
            Err(err)
                if err.kind() == io::ErrorKind::WouldBlock
                    || err.kind() == io::ErrorKind::TimedOut
                    || err.kind() == io::ErrorKind::Interrupted =>
            {
                continue;
            }
            Err(_) => return Err(HttpReadError::Io),
        }
    }
    Ok(buf)
}

fn read_http_request(
    reader: &mut BufReader<&TcpStream>,
    stop_flag: &AtomicBool,
    is_keepalive_next: bool,
) -> Result<Option<ParsedHttpRequest>, HttpReadError> {
    let line_deadline = Instant::now()
        + if is_keepalive_next {
            KEEPALIVE_IDLE_TIMEOUT
        } else {
            HTTP_READ_DEADLINE
        };

    let Some(request_line) =
        read_line_stoppable(reader, stop_flag, line_deadline, is_keepalive_next)?
    else {
        return Ok(None);
    };

    let header_deadline = Instant::now() + HTTP_READ_DEADLINE;
    let mut parts = request_line
        .trim_end_matches(['\r', '\n'])
        .split_whitespace();
    let method = parts
        .next()
        .ok_or(HttpReadError::Malformed)?
        .to_ascii_uppercase();
    let raw_target = parts.next().ok_or(HttpReadError::Malformed)?;
    let version = parts
        .next()
        .ok_or(HttpReadError::Malformed)?
        .to_ascii_uppercase();
    if !version.starts_with("HTTP/1.") {
        return Err(HttpReadError::Malformed);
    }

    let (raw_path, query) = match raw_target.split_once('?') {
        Some((p, q)) => (p.to_string(), q.to_string()),
        None => (raw_target.to_string(), String::new()),
    };

    let mut headers: BTreeMap<String, String> = BTreeMap::new();
    let mut upgrade_websocket = false;
    let mut sec_websocket_key = None;
    let mut connection_close = false;
    let mut connection_keep_alive = false;
    let mut content_length: Option<usize> = None;
    let mut saw_empty_line = false;

    for _ in 0..MAX_HEADER_LINES {
        let Some(line) = read_line_stoppable(reader, stop_flag, header_deadline, false)? else {
            return Err(HttpReadError::Malformed);
        };
        let trimmed = line.trim_end_matches(['\r', '\n']);
        if trimmed.is_empty() {
            saw_empty_line = true;
            break;
        }
        let Some((name, value)) = trimmed.split_once(':') else {
            return Err(HttpReadError::Malformed);
        };
        let name_lower = name.trim().to_ascii_lowercase();
        let val_trimmed = value.trim();

        if name_lower == "upgrade" && val_trimmed.eq_ignore_ascii_case("websocket") {
            upgrade_websocket = true;
        } else if name_lower == "sec-websocket-key" && !val_trimmed.is_empty() {
            sec_websocket_key = Some(val_trimmed.to_string());
        } else if name_lower == "connection" {
            for tok in val_trimmed.split(',') {
                let t = tok.trim();
                if t.eq_ignore_ascii_case("close") {
                    connection_close = true;
                } else if t.eq_ignore_ascii_case("keep-alive") {
                    connection_keep_alive = true;
                }
            }
        } else if name_lower == "transfer-encoding" {
            return Err(HttpReadError::NotImplemented);
        } else if name_lower == "content-length" {
            if val_trimmed.is_empty() || !val_trimmed.bytes().all(|b| b.is_ascii_digit()) {
                return Err(HttpReadError::Malformed);
            }
            let parsed_len = val_trimmed
                .parse::<usize>()
                .map_err(|_| HttpReadError::Malformed)?;
            if let Some(prev) = content_length {
                if prev != parsed_len {
                    return Err(HttpReadError::Malformed);
                }
            }
            if parsed_len > MAX_BODY_BYTES {
                return Err(HttpReadError::PayloadTooLarge);
            }
            content_length = Some(parsed_len);
        }

        headers
            .entry(name_lower)
            .and_modify(|existing| {
                existing.push_str(", ");
                existing.push_str(val_trimmed);
            })
            .or_insert_with(|| val_trimmed.to_string());
    }

    if !saw_empty_line {
        return Err(HttpReadError::TooManyHeaders);
    }

    let body = if let Some(len) = content_length.filter(|&n| n > 0) {
        read_exact_from_bufreader(reader, len, stop_flag, header_deadline)?
    } else {
        Vec::new()
    };

    let decoded_path = percent_decode_path(&raw_path).unwrap_or_else(|_| raw_path.clone());

    Ok(Some(ParsedHttpRequest {
        method,
        version,
        raw_path,
        decoded_path,
        query,
        headers,
        body,
        upgrade_websocket,
        sec_websocket_key,
        connection_close,
        connection_keep_alive,
    }))
}

fn handle_connection(
    stream: TcpStream,
    bound_port: u16,
    allow_lan: bool,
    mode: &ServerMode,
    stop_flag: &AtomicBool,
) {
    let _ = stream.set_read_timeout(Some(Duration::from_millis(50)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(2)));

    let mut reader = BufReader::new(&stream);

    for req_idx in 0..MAX_KEEPALIVE_REQUESTS {
        if stop_flag.load(Ordering::Acquire) {
            break;
        }

        let req = match read_http_request(&mut reader, stop_flag, req_idx > 0) {
            Ok(Some(req)) => req,
            Ok(None)
            | Err(HttpReadError::Stopped)
            | Err(HttpReadError::IdleExpired)
            | Err(HttpReadError::Io) => break,
            Err(HttpReadError::TimedOut) => {
                write_simple_response(
                    *reader.get_ref(),
                    "408 Request Timeout",
                    "text/plain; charset=utf-8",
                    b"Request Timeout\n",
                    false,
                    false,
                );
                break;
            }
            Err(HttpReadError::LineTooLong) | Err(HttpReadError::TooManyHeaders) => {
                write_simple_response(
                    *reader.get_ref(),
                    "431 Request Header Fields Too Large",
                    "text/plain; charset=utf-8",
                    b"Request Header Fields Too Large\n",
                    false,
                    false,
                );
                break;
            }
            Err(HttpReadError::PayloadTooLarge) => {
                write_simple_response(
                    *reader.get_ref(),
                    "413 Payload Too Large",
                    "text/plain; charset=utf-8",
                    b"Payload Too Large\n",
                    false,
                    false,
                );
                break;
            }
            Err(HttpReadError::NotImplemented) => {
                write_simple_response(
                    *reader.get_ref(),
                    "501 Not Implemented",
                    "text/plain; charset=utf-8",
                    b"Not Implemented\n",
                    false,
                    false,
                );
                break;
            }
            Err(HttpReadError::Malformed) => {
                write_simple_response(
                    *reader.get_ref(),
                    "400 Bad Request",
                    "text/plain; charset=utf-8",
                    b"Bad Request\n",
                    false,
                    false,
                );
                break;
            }
        };

        // Security: validate `Host` header against DNS rebinding when `allow_lan == false`.
        if !allow_lan {
            let host_val = req.headers.get("host").map(String::as_str);
            if let Some(h) = host_val {
                if !is_allowed_local_host(h, bound_port) {
                    write_simple_response(
                        *reader.get_ref(),
                        "403 Forbidden",
                        "text/plain; charset=utf-8",
                        b"Forbidden Host\n",
                        false,
                        req.method == "HEAD",
                    );
                    break;
                }
            } else if req.version == "HTTP/1.1" {
                write_simple_response(
                    *reader.get_ref(),
                    "400 Bad Request",
                    "text/plain; charset=utf-8",
                    b"Missing Host header\n",
                    false,
                    req.method == "HEAD",
                );
                break;
            }
        }

        // Security: validate raw/decoded path for malformed percent-encoding, traversal, `.env`, `.git`, internal DB.
        if percent_decode_path(&req.raw_path).is_err() || is_forbidden_rel_path(&req.decoded_path) {
            write_simple_response(
                *reader.get_ref(),
                "403 Forbidden",
                "text/plain; charset=utf-8",
                b"Forbidden\n",
                false,
                req.method == "HEAD",
            );
            break;
        }

        // WebSocket upgrades (both M0 `/hmr` and Vite `/__vibearbor_hmr`)
        if req.decoded_path == "/hmr" {
            if req.upgrade_websocket {
                if let Some(key) = req.sec_websocket_key.as_deref() {
                    drop(reader);
                    ws::handle_hmr_connection(stream, key, stop_flag);
                    return;
                }
            }
            write_simple_response(
                *reader.get_ref(),
                "400 Bad Request",
                "text/plain; charset=utf-8",
                b"Expected WebSocket upgrade with Sec-WebSocket-Key\n",
                false,
                false,
            );
            break;
        }

        if req.decoded_path == "/__vibearbor_hmr" {
            if req.upgrade_websocket {
                if let Some(key) = req.sec_websocket_key.as_deref() {
                    drop(reader);
                    ws::handle_vibearbor_hmr_connection(stream, key, bound_port, stop_flag);
                    return;
                }
            }
            write_simple_response(
                *reader.get_ref(),
                "400 Bad Request",
                "text/plain; charset=utf-8",
                b"Expected WebSocket upgrade with Sec-WebSocket-Key\n",
                false,
                false,
            );
            break;
        }

        let is_last_req = req_idx + 1 >= MAX_KEEPALIVE_REQUESTS;
        let wants_keepalive = !is_last_req
            && !req.connection_close
            && (req.version == "HTTP/1.1" || req.connection_keep_alive);
        let is_head = req.method == "HEAD";

        match mode {
            ServerMode::Smoke {
                bound_port,
                root_dir,
            } => {
                if req.method != "GET" {
                    write_simple_response(
                        *reader.get_ref(),
                        "405 Method Not Allowed",
                        "text/plain; charset=utf-8",
                        b"Method Not Allowed\n",
                        wants_keepalive,
                        false,
                    );
                } else {
                    match req.decoded_path.as_str() {
                        "/" | "/index.html" => {
                            if let Some(bytes) = root_dir.as_deref().and_then(load_safe_index_html)
                            {
                                write_simple_response(
                                    *reader.get_ref(),
                                    "200 OK",
                                    "text/html; charset=utf-8",
                                    &bytes,
                                    wants_keepalive,
                                    false,
                                );
                            } else {
                                let html = built_in_diagnostic_html(*bound_port);
                                write_simple_response(
                                    *reader.get_ref(),
                                    "200 OK",
                                    "text/html; charset=utf-8",
                                    html.as_bytes(),
                                    wants_keepalive,
                                    false,
                                );
                            }
                        }
                        "/health" => {
                            let body = format!(
                                r#"{{"status":"ok","runtime":"vibearbor-smoke-runtime","port":{bound_port}}}"#
                            );
                            write_simple_response(
                                *reader.get_ref(),
                                "200 OK",
                                "application/json; charset=utf-8",
                                body.as_bytes(),
                                wants_keepalive,
                                false,
                            );
                        }
                        _ => {
                            write_simple_response(
                                *reader.get_ref(),
                                "404 Not Found",
                                "text/plain; charset=utf-8",
                                b"Not Found\n",
                                wants_keepalive,
                                false,
                            );
                        }
                    }
                }
            }
            ServerMode::Dev(vite_state) => {
                if !matches!(
                    req.method.as_str(),
                    "GET" | "HEAD" | "POST" | "PUT" | "PATCH" | "DELETE" | "OPTIONS"
                ) {
                    write_simple_response(
                        *reader.get_ref(),
                        "405 Method Not Allowed",
                        "text/plain; charset=utf-8",
                        b"Method Not Allowed\n",
                        wants_keepalive,
                        is_head,
                    );
                } else {
                    let req_data = HttpRequestData {
                        method: req.method,
                        path: req.decoded_path,
                        query: req.query,
                        headers: req.headers,
                        body: req.body,
                    };
                    let resp = vite_server::handle_request(vite_state, &req_data);
                    write_full_response(*reader.get_ref(), &resp, wants_keepalive, is_head);
                }
            }
        }

        if !wants_keepalive {
            break;
        }
    }
}

fn write_simple_response(
    stream: impl Write,
    status: &str,
    content_type: &str,
    body: &[u8],
    keep_alive: bool,
    head_only: bool,
) {
    let resp = HttpResponseData {
        status_line: status.to_string(),
        content_type: content_type.to_string(),
        extra_headers: vec![("Cache-Control".to_string(), "no-store".to_string())],
        body: body.to_vec(),
    };
    write_full_response(stream, &resp, keep_alive, head_only);
}

fn write_full_response(
    mut stream: impl Write,
    resp: &HttpResponseData,
    keep_alive: bool,
    head_only: bool,
) {
    let mut header = format!("HTTP/1.1 {}\r\n", resp.status_line);
    if !resp.content_type.is_empty() {
        header.push_str(&format!("Content-Type: {}\r\n", resp.content_type));
    }
    if !resp.status_line.starts_with("304 ") && !resp.status_line.starts_with("204 ") {
        header.push_str(&format!("Content-Length: {}\r\n", resp.body.len()));
    }
    for (k, v) in &resp.extra_headers {
        let safe_k = k.replace(['\r', '\n'], "");
        let safe_v = v.replace(['\r', '\n'], "");
        header.push_str(&format!("{safe_k}: {safe_v}\r\n"));
    }
    if keep_alive {
        header.push_str("Connection: keep-alive\r\nKeep-Alive: timeout=15, max=100\r\n\r\n");
    } else {
        header.push_str("Connection: close\r\n\r\n");
    }

    if stream.write_all(header.as_bytes()).is_ok() {
        if !head_only
            && !resp.body.is_empty()
            && !resp.status_line.starts_with("304 ")
            && !resp.status_line.starts_with("204 ")
        {
            let _ = stream.write_all(&resp.body);
        }
        let _ = stream.flush();
    }
}

// ---------------------------------------------------------------------------
// Security Helpers
// ---------------------------------------------------------------------------

pub fn is_allowed_local_host(host_header: &str, bound_port: u16) -> bool {
    let trimmed = host_header.trim();
    if trimmed.is_empty() {
        return false;
    }

    if let Some(rest) = trimmed.strip_prefix('[') {
        let Some((ip, after)) = rest.split_once(']') else {
            return false;
        };
        if !ip.eq_ignore_ascii_case("::1") {
            return false;
        }
        if after.is_empty() {
            return true;
        }
        if let Some(port_str) = after.strip_prefix(':') {
            return port_str.parse::<u16>().ok() == Some(bound_port);
        }
        return false;
    }

    let (hostname, port_opt) = match trimmed.rsplit_once(':') {
        Some((h, p)) => (h, Some(p)),
        None => (trimmed, None),
    };

    let host_ok = hostname.eq_ignore_ascii_case("localhost") || hostname == "127.0.0.1";
    if !host_ok {
        return false;
    }

    match port_opt {
        None => true,
        Some(p) => p.parse::<u16>().ok() == Some(bound_port),
    }
}

pub fn percent_decode_path(raw: &str) -> Result<String, ()> {
    let bytes = raw.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0usize;

    while i < bytes.len() {
        if bytes[i] == b'%' {
            if i + 2 >= bytes.len() {
                return Err(());
            }
            let h = from_hex(bytes[i + 1]).ok_or(())?;
            let l = from_hex(bytes[i + 2]).ok_or(())?;
            let decoded = (h << 4) | l;
            if decoded == 0 {
                return Err(());
            }
            out.push(decoded);
            i += 3;
        } else {
            if bytes[i] == 0 {
                return Err(());
            }
            out.push(bytes[i]);
            i += 1;
        }
    }

    String::from_utf8(out).map_err(|_| ())
}

fn from_hex(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

pub fn is_forbidden_rel_path(path: &str) -> bool {
    if path.contains('\0') || path.contains('\\') {
        return true;
    }

    let segments: Vec<&str> = path.split('/').filter(|s| !s.is_empty()).collect();
    for seg in &segments {
        let lower = seg.to_ascii_lowercase();
        if lower == ".." || lower == ".git" || lower == ".env" || lower.starts_with(".env.") {
            return true;
        }
    }

    for pair in segments.windows(2) {
        if pair[0].eq_ignore_ascii_case("VibeArborInternal.noindex")
            && pair[1].eq_ignore_ascii_case("db")
        {
            return true;
        }
    }

    false
}

/// Returns `true` if a canonicalized filesystem path traverses `.git`, `.env`, `.env.*`,
/// or `VibeArborInternal.noindex/db` (case-insensitive).
pub fn is_forbidden_fs_path(canon: &Path) -> bool {
    let normals: Vec<String> = canon
        .components()
        .filter_map(|c| match c {
            Component::Normal(os) => Some(os.to_string_lossy().to_ascii_lowercase()),
            _ => None,
        })
        .collect();

    for seg in &normals {
        if seg == ".git" || seg == ".env" || seg.starts_with(".env.") {
            return true;
        }
    }

    for pair in normals.windows(2) {
        if pair[0] == "vibearborinternal.noindex" && pair[1] == "db" {
            return true;
        }
    }

    false
}

/// Reads `<root_dir>/index.html` only if it resolves strictly inside `root_dir`.
fn load_safe_index_html(root_dir: &Path) -> Option<Vec<u8>> {
    if root_dir
        .components()
        .any(|c| matches!(c, Component::ParentDir))
    {
        return None;
    }

    let canon_root = fs::canonicalize(root_dir).ok()?;
    let candidate = canon_root.join("index.html");
    let canon_candidate = fs::canonicalize(&candidate).ok()?;

    if is_forbidden_fs_path(&canon_candidate) {
        return None;
    }

    if canon_candidate.parent() != Some(canon_root.as_path()) {
        return None;
    }
    if canon_candidate.file_name() != Some(OsStr::new("index.html")) {
        return None;
    }
    let metadata = fs::metadata(&canon_candidate).ok()?;
    if !metadata.is_file() {
        return None;
    }

    fs::read(&canon_candidate).ok()
}

fn built_in_diagnostic_html(port: u16) -> String {
    format!(
        r#"<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1.0" />
  <title>VibeArbor Smoke Runtime</title>
  <style>
    :root {{ color-scheme: dark light; font-family: -apple-system, system-ui, sans-serif; }}
    body {{ margin: 24px; line-height: 1.5; }}
    .card {{ border: 1px solid #8884; border-radius: 12px; padding: 16px; max-width: 640px; }}
    button {{ padding: 8px 14px; border-radius: 8px; border: 1px solid #8886; cursor: pointer; margin-right: 8px; }}
    pre {{ background: #0002; padding: 12px; border-radius: 8px; overflow-x: auto; max-height: 260px; }}
  </style>
</head>
<body>
  <div class="card">
    <h1>VibeArbor Smoke Runtime</h1>
    <p>HTTP + WebSocket loopback diagnostic on port <strong>{port}</strong>.</p>
    <p>WebSocket status: <strong id="ws-status">connecting...</strong></p>
    <div>
      <button id="btn-ping" type="button">Send HMR Ping</button>
      <button id="btn-reload" type="button">Trigger HMR Reload</button>
    </div>
    <pre id="log"></pre>
  </div>
  <script>
    (function () {{
      var statusEl = document.getElementById("ws-status");
      var logEl = document.getElementById("log");
      var proto = location.protocol === "https:" ? "wss://" : "ws://";
      var wsUrl = proto + location.host + "/hmr";
      var socket = new WebSocket(wsUrl);
      var heartbeatTimer = null;

      function appendLog(msg) {{
        var line = "[" + new Date().toISOString() + "] " + msg;
        console.log("[VibeArborHMR]", line);
        logEl.textContent += line + "\n";
      }}

      socket.addEventListener("open", function () {{
        statusEl.textContent = "connected (" + wsUrl + ")";
        appendLog("connected to " + wsUrl);
        heartbeatTimer = setInterval(function () {{
          if (socket.readyState === WebSocket.OPEN) {{
            socket.send("ping");
            appendLog("tx: ping");
          }}
        }}, 5000);
      }});

      socket.addEventListener("message", function (event) {{
        appendLog("rx: " + event.data);
      }});

      socket.addEventListener("close", function () {{
        statusEl.textContent = "closed";
        appendLog("websocket closed");
        if (heartbeatTimer !== null) {{
          clearInterval(heartbeatTimer);
          heartbeatTimer = null;
        }}
      }});

      socket.addEventListener("error", function () {{
        statusEl.textContent = "error";
        appendLog("websocket error");
      }});

      document.getElementById("btn-ping").addEventListener("click", function () {{
        if (socket.readyState === WebSocket.OPEN) {{
          socket.send("ping");
          appendLog("tx: ping (manual)");
        }}
      }});

      document.getElementById("btn-reload").addEventListener("click", function () {{
        if (socket.readyState === WebSocket.OPEN) {{
          socket.send("hmr-trigger");
          appendLog("tx: hmr-trigger");
        }}
      }});
    }})();
  </script>
</body>
</html>
"#
    )
}
