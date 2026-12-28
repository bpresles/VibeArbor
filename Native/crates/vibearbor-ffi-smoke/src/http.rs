//! Minimal pure-Rust HTTP/1.1 + WebSocket (`/hmr`) loopback server.

use std::ffi::OsStr;
use std::fs;
use std::io::{self, BufRead, BufReader, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use crate::ws;

const MAX_HEADER_LINES: usize = 64;
const MAX_LINE_BYTES: usize = 8192;
const MAX_CONCURRENT_CONNECTIONS: usize = 16;
const HTTP_READ_DEADLINE: Duration = Duration::from_secs(5);

static SERVER_LIFECYCLE: Mutex<Option<ServerHandle>> = Mutex::new(None);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StartError {
    InvalidRootDir = -2,
    BindFailed = -3,
    LocalAddrFailed = -4,
}

struct ServerHandle {
    stop_flag: Arc<AtomicBool>,
    accept_thread: Option<JoinHandle<()>>,
    worker_threads: Arc<Mutex<Vec<JoinHandle<()>>>>,
}

impl ServerHandle {
    fn shutdown(mut self) {
        self.stop_flag.store(true, Ordering::Release);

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

struct ActiveConnectionGuard(Arc<AtomicUsize>);

impl Drop for ActiveConnectionGuard {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::AcqRel);
    }
}

/// Stops any active HTTP server and waits for its threads to exit.
pub fn stop_server() {
    let mut guard = SERVER_LIFECYCLE.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(handle) = guard.take() {
        handle.shutdown();
    }
}

/// Starts (or restarts) the smoke-runtime HTTP/WebSocket server under a single lifecycle lock.
pub fn start_server(
    requested_port: u16,
    root_dir: Option<PathBuf>,
    allow_lan: bool,
) -> Result<u16, StartError> {
    let mut guard = SERVER_LIFECYCLE.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(existing) = guard.take() {
        existing.shutdown();
    }

    let sanitized_root = match root_dir {
        Some(path) if !path.as_os_str().is_empty() => {
            if path.components().any(|c| matches!(c, Component::ParentDir)) {
                return Err(StartError::InvalidRootDir);
            }
            Some(path)
        }
        _ => None,
    };

    let bind_ip = if allow_lan {
        [0, 0, 0, 0]
    } else {
        [127, 0, 0, 1]
    };
    let bind_addr = SocketAddr::from((bind_ip, requested_port));
    let listener = TcpListener::bind(bind_addr).map_err(|_| StartError::BindFailed)?;
    listener
        .set_nonblocking(true)
        .map_err(|_| StartError::BindFailed)?;
    let bound_port = listener
        .local_addr()
        .map_err(|_| StartError::LocalAddrFailed)?
        .port();

    let stop_flag = Arc::new(AtomicBool::new(false));
    let worker_threads: Arc<Mutex<Vec<JoinHandle<()>>>> = Arc::new(Mutex::new(Vec::new()));
    let active_connections = Arc::new(AtomicUsize::new(0));

    let accept_stop = Arc::clone(&stop_flag);
    let accept_workers = Arc::clone(&worker_threads);
    let accept_active = Arc::clone(&active_connections);
    let accept_root = sanitized_root;

    let accept_thread = thread::spawn(move || {
        accept_loop(
            listener,
            bound_port,
            accept_root,
            accept_stop,
            accept_workers,
            accept_active,
        );
    });

    *guard = Some(ServerHandle {
        stop_flag,
        accept_thread: Some(accept_thread),
        worker_threads,
    });

    Ok(bound_port)
}

fn accept_loop(
    listener: TcpListener,
    bound_port: u16,
    root_dir: Option<PathBuf>,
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
                    write_http_response(
                        &mut stream,
                        "503 Service Unavailable",
                        "text/plain; charset=utf-8",
                        b"Too many concurrent connections\n",
                    );
                    continue;
                }

                active_connections.fetch_add(1, Ordering::AcqRel);
                let guard = ActiveConnectionGuard(Arc::clone(&active_connections));
                let conn_stop = Arc::clone(&stop_flag);
                let conn_root = root_dir.clone();

                let worker = thread::spawn(move || {
                    let _conn_guard = guard;
                    handle_connection(stream, bound_port, conn_root.as_deref(), &conn_stop);
                });

                let mut list = worker_threads.lock().unwrap_or_else(|e| e.into_inner());
                list.retain(|h| !h.is_finished());
                list.push(worker);
            }
            Err(err) if err.kind() == io::ErrorKind::WouldBlock => {
                thread::sleep(Duration::from_millis(10));
            }
            Err(_) => {
                if stop_flag.load(Ordering::Acquire) {
                    break;
                }
                thread::sleep(Duration::from_millis(10));
            }
        }
    }
}

struct HttpRequest {
    method: String,
    path: String,
    upgrade_websocket: bool,
    sec_websocket_key: Option<String>,
}

#[derive(Debug, PartialEq, Eq)]
enum HttpReadError {
    Stopped,
    TimedOut,
    LineTooLong,
    TooManyHeaders,
    Malformed,
    Io,
}

fn read_line_stoppable(
    reader: &mut BufReader<&TcpStream>,
    stop_flag: &AtomicBool,
    deadline: Instant,
) -> Result<Option<String>, HttpReadError> {
    let mut line = Vec::new();
    loop {
        if stop_flag.load(Ordering::Acquire) {
            return Err(HttpReadError::Stopped);
        }
        if Instant::now() >= deadline {
            return Err(HttpReadError::TimedOut);
        }
        match reader.fill_buf() {
            Ok([]) => {
                if line.is_empty() {
                    return Ok(None);
                }
                // EOF before '\n' indicates a truncated/unterminated request or header line.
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

fn read_http_request(
    stream: &TcpStream,
    stop_flag: &AtomicBool,
) -> Result<Option<HttpRequest>, HttpReadError> {
    let mut reader = BufReader::new(stream);
    let deadline = Instant::now() + HTTP_READ_DEADLINE;

    let Some(request_line) = read_line_stoppable(&mut reader, stop_flag, deadline)? else {
        return Ok(None);
    };

    let mut parts = request_line
        .trim_end_matches(['\r', '\n'])
        .split_whitespace();
    let method = parts.next().ok_or(HttpReadError::Malformed)?.to_string();
    let raw_target = parts.next().ok_or(HttpReadError::Malformed)?;
    let _version = parts.next().ok_or(HttpReadError::Malformed)?;
    let path = raw_target
        .split('?')
        .next()
        .unwrap_or(raw_target)
        .to_string();

    let mut upgrade_websocket = false;
    let mut sec_websocket_key = None;
    let mut saw_empty_line = false;

    for _ in 0..MAX_HEADER_LINES {
        let Some(line) = read_line_stoppable(&mut reader, stop_flag, deadline)? else {
            return Err(HttpReadError::Malformed);
        };
        let trimmed = line.trim_end_matches(['\r', '\n']);
        if trimmed.is_empty() {
            saw_empty_line = true;
            break;
        }
        if let Some((name, value)) = trimmed.split_once(':') {
            let name_lower = name.trim().to_ascii_lowercase();
            let val_trimmed = value.trim();
            if name_lower == "upgrade" && val_trimmed.eq_ignore_ascii_case("websocket") {
                upgrade_websocket = true;
            } else if name_lower == "sec-websocket-key" && !val_trimmed.is_empty() {
                sec_websocket_key = Some(val_trimmed.to_string());
            }
        }
    }

    if !saw_empty_line {
        return Err(HttpReadError::TooManyHeaders);
    }

    Ok(Some(HttpRequest {
        method,
        path,
        upgrade_websocket,
        sec_websocket_key,
    }))
}

fn handle_connection(
    mut stream: TcpStream,
    bound_port: u16,
    root_dir: Option<&Path>,
    stop_flag: &AtomicBool,
) {
    let _ = stream.set_read_timeout(Some(Duration::from_millis(100)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(2)));

    let req = match read_http_request(&stream, stop_flag) {
        Ok(Some(req)) => req,
        Ok(None) | Err(HttpReadError::Stopped) | Err(HttpReadError::Io) => return,
        Err(HttpReadError::TimedOut) => {
            write_http_response(
                &mut stream,
                "408 Request Timeout",
                "text/plain; charset=utf-8",
                b"Request Timeout\n",
            );
            return;
        }
        Err(HttpReadError::LineTooLong) | Err(HttpReadError::TooManyHeaders) => {
            write_http_response(
                &mut stream,
                "431 Request Header Fields Too Large",
                "text/plain; charset=utf-8",
                b"Request Header Fields Too Large\n",
            );
            return;
        }
        Err(HttpReadError::Malformed) => {
            write_http_response(
                &mut stream,
                "400 Bad Request",
                "text/plain; charset=utf-8",
                b"Bad Request\n",
            );
            return;
        }
    };

    if req.method != "GET" {
        write_http_response(
            &mut stream,
            "405 Method Not Allowed",
            "text/plain; charset=utf-8",
            b"Method Not Allowed\n",
        );
        return;
    }

    match req.path.as_str() {
        "/" | "/index.html" => {
            if let Some(bytes) = root_dir.and_then(load_safe_index_html) {
                write_http_response(&mut stream, "200 OK", "text/html; charset=utf-8", &bytes);
            } else {
                let html = built_in_diagnostic_html(bound_port);
                write_http_response(
                    &mut stream,
                    "200 OK",
                    "text/html; charset=utf-8",
                    html.as_bytes(),
                );
            }
        }
        "/health" => {
            let body = format!(
                r#"{{"status":"ok","runtime":"vibearbor-smoke-runtime","port":{bound_port}}}"#
            );
            write_http_response(
                &mut stream,
                "200 OK",
                "application/json; charset=utf-8",
                body.as_bytes(),
            );
        }
        "/hmr" => {
            if req.upgrade_websocket {
                if let Some(key) = req.sec_websocket_key.as_deref() {
                    ws::handle_hmr_connection(stream, key, stop_flag);
                    return;
                }
            }
            write_http_response(
                &mut stream,
                "400 Bad Request",
                "text/plain; charset=utf-8",
                b"Expected WebSocket upgrade with Sec-WebSocket-Key\n",
            );
        }
        _ => {
            write_http_response(
                &mut stream,
                "404 Not Found",
                "text/plain; charset=utf-8",
                b"Not Found\n",
            );
        }
    }
}

fn write_http_response(stream: &mut TcpStream, status: &str, content_type: &str, body: &[u8]) {
    let header = format!(
        "HTTP/1.1 {status}\r\n\
         Content-Type: {content_type}\r\n\
         Content-Length: {}\r\n\
         Cache-Control: no-store\r\n\
         Connection: close\r\n\
         \r\n",
        body.len()
    );
    if stream.write_all(header.as_bytes()).is_ok() {
        let _ = stream.write_all(body);
        let _ = stream.flush();
    }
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
