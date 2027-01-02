//! Pure-Rust zero-dependency filesystem & inspection utilities:
//! `du`, `tree`, and `file`.

use std::fs::{self, File};
use std::io::Read;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};

use crate::output::{BoundedStringSink, OutputSink, SinkError};
use crate::sandbox::SandboxPolicy;

const MAX_FS_DEPTH: usize = 256;
const FILE_PEEK_BYTES: usize = 8192;
const MAX_JSON_INSPECT_BYTES: u64 = 1024 * 1024;

#[derive(Clone, Copy)]
struct DuOpts {
    summarize: bool,
    human: bool,
    bytes_mode: bool,
    all_files: bool,
    max_depth: Option<usize>,
}

fn format_du_size(bytes: u64, opts: DuOpts) -> String {
    if opts.bytes_mode {
        return bytes.to_string();
    }
    if opts.human {
        if bytes < 1024 {
            return bytes.to_string();
        }
        let units = ['K', 'M', 'G', 'T', 'P'];
        let mut val = bytes as f64;
        let mut unit = 'K';
        for u in units {
            val /= 1024.0;
            unit = u;
            if val < 1024.0 {
                break;
            }
        }
        if val < 10.0 {
            format!("{val:.1}{unit}")
        } else {
            format!("{val:.0}{unit}")
        }
    } else if bytes == 0 {
        "0".to_string()
    } else {
        bytes.div_ceil(1024).to_string()
    }
}

pub fn run_du(
    args: &[String],
    cwd: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
) -> (i32, String, String) {
    let mut opts = DuOpts {
        summarize: false,
        human: false,
        bytes_mode: false,
        all_files: false,
        max_depth: None,
    };
    let mut paths = Vec::new();
    let mut end_of_opts = false;
    let mut i = 0usize;

    while i < args.len() {
        let arg = &args[i];
        if !end_of_opts && arg == "--" {
            end_of_opts = true;
            i += 1;
            continue;
        }
        if !end_of_opts && arg.starts_with("--") {
            if arg == "--summarize" {
                opts.summarize = true;
            } else if arg == "--human-readable" {
                opts.human = true;
            } else if arg == "--bytes" {
                opts.bytes_mode = true;
            } else if arg == "--all" {
                opts.all_files = true;
            } else if arg == "--max-depth" {
                i += 1;
                let Some(val) = args.get(i) else {
                    return (
                        2,
                        String::new(),
                        "du: --max-depth requires a numeric argument\n".to_string(),
                    );
                };
                match val.parse::<usize>() {
                    Ok(d) => opts.max_depth = Some(d),
                    Err(_) => {
                        return (
                            2,
                            String::new(),
                            format!("du: invalid max depth '{val}'\n"),
                        );
                    }
                }
            } else if let Some(val) = arg.strip_prefix("--max-depth=") {
                match val.parse::<usize>() {
                    Ok(d) => opts.max_depth = Some(d),
                    Err(_) => {
                        return (
                            2,
                            String::new(),
                            format!("du: invalid max depth '{val}'\n"),
                        );
                    }
                }
            } else {
                return (2, String::new(), format!("du: unknown option '{arg}'\n"));
            }
            i += 1;
            continue;
        }
        if !end_of_opts && arg.starts_with('-') && arg.len() > 1 {
            let chars: Vec<char> = arg[1..].chars().collect();
            let mut j = 0usize;
            while j < chars.len() {
                match chars[j] {
                    's' => opts.summarize = true,
                    'h' => opts.human = true,
                    'b' => opts.bytes_mode = true,
                    'a' => opts.all_files = true,
                    'k' => opts.bytes_mode = false,
                    'd' => {
                        let rest: String = chars[j + 1..].iter().collect();
                        let val = if !rest.is_empty() {
                            rest
                        } else {
                            i += 1;
                            let Some(next) = args.get(i) else {
                                return (
                                    2,
                                    String::new(),
                                    "du: -d requires a numeric argument\n".to_string(),
                                );
                            };
                            next.clone()
                        };
                        match val.parse::<usize>() {
                            Ok(d) => opts.max_depth = Some(d),
                            Err(_) => {
                                return (
                                    2,
                                    String::new(),
                                    format!("du: invalid max depth '{val}'\n"),
                                );
                            }
                        }
                        break;
                    }
                    other => {
                        return (2, String::new(), format!("du: unknown option '-{other}'\n"));
                    }
                }
                j += 1;
            }
            i += 1;
            continue;
        }
        paths.push(arg.clone());
        i += 1;
    }

    if paths.is_empty() {
        paths.push(".".to_string());
    }
    if opts.summarize {
        opts.max_depth = Some(0);
    }

    let mut sink = BoundedStringSink::default_bounded();
    let mut err = String::new();
    let mut exit_code = 0;

    for raw in &paths {
        if interrupt_flag.load(Ordering::SeqCst) {
            return (130, sink.take_string(), "Interrupted\n".to_string());
        }
        let resolved = match sandbox.resolve_path(cwd, raw) {
            Ok(p) => p,
            Err(e) => {
                err.push_str(&format!("du: {e}\n"));
                exit_code = 1;
                continue;
            }
        };
        let meta = match fs::symlink_metadata(&resolved) {
            Ok(m) => m,
            Err(e) => {
                err.push_str(&format!("du: {raw}: {e}\n"));
                exit_code = 1;
                continue;
            }
        };
        if meta.file_type().is_symlink() {
            continue;
        }
        if meta.is_dir() {
            match du_visit_dir(
                &resolved,
                raw,
                0,
                opts,
                sandbox,
                interrupt_flag,
                &mut sink,
                &mut err,
                &mut exit_code,
            ) {
                Ok(_) => {}
                Err(SinkError::Interrupted) => {
                    return (130, sink.take_string(), "Interrupted\n".to_string())
                }
                Err(SinkError::BrokenPipe) => return (141, sink.take_string(), err),
                Err(SinkError::LimitReached { .. }) => {
                    err.push_str(&sink.limit_warning("du"));
                    return (1, sink.take_string(), err);
                }
            }
        } else {
            let sz = format_du_size(meta.len(), opts);
            match sink.write_line(&format!("{sz}\t{raw}")) {
                Ok(()) => {}
                Err(SinkError::LimitReached { .. }) => {
                    err.push_str(&sink.limit_warning("du"));
                    return (1, sink.take_string(), err);
                }
                Err(SinkError::BrokenPipe) => return (141, sink.take_string(), err),
                Err(SinkError::Interrupted) => {
                    return (130, sink.take_string(), "Interrupted\n".to_string())
                }
            }
        }
    }

    (exit_code, sink.take_string(), err)
}

#[allow(clippy::too_many_arguments)]
fn du_visit_dir(
    path: &Path,
    display: &str,
    depth: usize,
    opts: DuOpts,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
    out: &mut dyn OutputSink,
    err: &mut String,
    exit_code: &mut i32,
) -> Result<u64, SinkError> {
    if interrupt_flag.load(Ordering::SeqCst) {
        return Err(SinkError::Interrupted);
    }
    if out.is_broken() {
        return Err(SinkError::BrokenPipe);
    }
    if !path.starts_with(&sandbox.root) || sandbox.is_protected_db_path(path) {
        return Ok(0);
    }
    if depth >= MAX_FS_DEPTH {
        return Ok(0);
    }

    let read_dir = match fs::read_dir(path) {
        Ok(rd) => rd,
        Err(e) => {
            err.push_str(&format!("du: {display}: {e}\n"));
            *exit_code = 1;
            return Ok(0);
        }
    };

    let mut entries: Vec<(String, std::path::PathBuf, fs::Metadata)> = Vec::new();
    for item in read_dir.flatten() {
        if interrupt_flag.load(Ordering::SeqCst) {
            return Err(SinkError::Interrupted);
        }
        let child_path = item.path();
        if !child_path.starts_with(&sandbox.root) || sandbox.is_protected_db_path(&child_path) {
            continue;
        }
        let Ok(meta) = fs::symlink_metadata(&child_path) else {
            continue;
        };
        if meta.file_type().is_symlink() {
            continue;
        }
        let name = item.file_name().to_string_lossy().into_owned();
        entries.push((name, child_path, meta));
    }
    entries.sort_by(|a, b| a.0.cmp(&b.0));

    let mut total_bytes: u64 = 0;
    for (name, child_path, meta) in entries {
        let child_disp = if display == "/" {
            format!("/{name}")
        } else {
            format!("{}/{name}", display.trim_end_matches('/'))
        };
        if meta.is_dir() {
            let sub_bytes = du_visit_dir(
                &child_path,
                &child_disp,
                depth + 1,
                opts,
                sandbox,
                interrupt_flag,
                out,
                err,
                exit_code,
            )?;
            total_bytes = total_bytes.saturating_add(sub_bytes);
        } else {
            let fbytes = meta.len();
            total_bytes = total_bytes.saturating_add(fbytes);
            if opts.all_files && opts.max_depth.is_none_or(|d| depth + 1 <= d) {
                let sz = format_du_size(fbytes, opts);
                out.write_line(&format!("{sz}\t{child_disp}"))?;
            }
        }
    }

    if opts.max_depth.is_none_or(|d| depth <= d) {
        let sz = format_du_size(total_bytes, opts);
        out.write_line(&format!("{sz}\t{display}"))?;
    }

    Ok(total_bytes)
}

#[derive(Clone, Copy)]
struct TreeOpts {
    max_level: Option<usize>,
    show_all: bool,
    dirs_only: bool,
    no_report: bool,
}

pub fn run_tree(
    args: &[String],
    cwd: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
) -> (i32, String, String) {
    let mut sink = BoundedStringSink::default_bounded();
    let (code, err) = run_tree_to_sink(args, cwd, sandbox, interrupt_flag, &mut sink);
    (code, sink.take_string(), err)
}

pub fn run_tree_to_sink(
    args: &[String],
    cwd: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
    out: &mut dyn OutputSink,
) -> (i32, String) {
    let mut opts = TreeOpts {
        max_level: None,
        show_all: false,
        dirs_only: false,
        no_report: false,
    };
    let mut paths = Vec::new();
    let mut end_of_opts = false;
    let mut i = 0usize;

    while i < args.len() {
        let arg = &args[i];
        if !end_of_opts && arg == "--" {
            end_of_opts = true;
            i += 1;
            continue;
        }
        if !end_of_opts && arg == "--noreport" {
            opts.no_report = true;
            i += 1;
            continue;
        }
        if !end_of_opts && arg.starts_with("--") {
            return (2, format!("tree: unknown option '{arg}'\n"));
        }
        if !end_of_opts && arg.starts_with('-') && arg.len() > 1 {
            let chars: Vec<char> = arg[1..].chars().collect();
            let mut j = 0usize;
            while j < chars.len() {
                match chars[j] {
                    'a' => opts.show_all = true,
                    'd' => opts.dirs_only = true,
                    'L' => {
                        let rest: String = chars[j + 1..].iter().collect();
                        let val = if !rest.is_empty() {
                            rest
                        } else {
                            i += 1;
                            let Some(next) = args.get(i) else {
                                return (
                                    2,
                                    "tree: -L requires a positive integer depth\n".to_string(),
                                );
                            };
                            next.clone()
                        };
                        match val.parse::<usize>() {
                            Ok(lvl) if lvl >= 1 => opts.max_level = Some(lvl),
                            _ => {
                                return (
                                    2,
                                    format!("tree: invalid level '{val}', must be >= 1\n"),
                                );
                            }
                        }
                        break;
                    }
                    other => {
                        return (2, format!("tree: unknown option '-{other}'\n"));
                    }
                }
                j += 1;
            }
            i += 1;
            continue;
        }
        paths.push(arg.clone());
        i += 1;
    }

    if paths.is_empty() {
        paths.push(".".to_string());
    }

    let mut err = String::new();
    let mut exit_code = 0;
    let mut dir_count = 0usize;
    let mut file_count = 0usize;

    let map_sink_err = |e: SinkError, err_buf: &mut String| -> (i32, String) {
        match e {
            SinkError::Interrupted => (130, "Interrupted\n".to_string()),
            SinkError::BrokenPipe => (141, err_buf.clone()),
            SinkError::LimitReached {
                bytes_cap,
                lines_cap,
            } => {
                err_buf.push_str(&format!(
                    "tree: output truncated at {bytes_cap} bytes / {lines_cap} lines\n"
                ));
                (1, err_buf.clone())
            }
        }
    };

    for raw in &paths {
        if interrupt_flag.load(Ordering::SeqCst) {
            return (130, "Interrupted\n".to_string());
        }
        if out.is_broken() {
            return (141, err);
        }
        let resolved = match sandbox.resolve_path(cwd, raw) {
            Ok(p) => p,
            Err(e) => {
                err.push_str(&format!("tree: {e}\n"));
                exit_code = 1;
                continue;
            }
        };
        let meta = match fs::symlink_metadata(&resolved) {
            Ok(m) => m,
            Err(e) => {
                err.push_str(&format!("tree: {raw}: {e}\n"));
                exit_code = 1;
                continue;
            }
        };
        if !meta.is_dir() {
            if let Err(e) = out.write_line(&format!("{raw} [error opening dir]")) {
                return map_sink_err(e, &mut err);
            }
            exit_code = 1;
            continue;
        }

        if let Err(e) = out.write_line(raw) {
            return map_sink_err(e, &mut err);
        }
        if let Err(e) = tree_visit_dir(
            &resolved,
            "",
            1,
            opts,
            sandbox,
            interrupt_flag,
            out,
            &mut dir_count,
            &mut file_count,
        ) {
            return map_sink_err(e, &mut err);
        }
    }

    if !opts.no_report {
        let dir_word = if dir_count == 1 {
            "directory"
        } else {
            "directories"
        };
        let report = if opts.dirs_only {
            format!("\n{dir_count} {dir_word}")
        } else {
            let file_word = if file_count == 1 { "file" } else { "files" };
            format!("\n{dir_count} {dir_word}, {file_count} {file_word}")
        };
        if let Err(e) = out.write_line(&report) {
            return map_sink_err(e, &mut err);
        }
    }

    (exit_code, err)
}

#[allow(clippy::too_many_arguments)]
fn tree_visit_dir(
    path: &Path,
    prefix: &str,
    depth: usize,
    opts: TreeOpts,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
    out: &mut dyn OutputSink,
    dir_count: &mut usize,
    file_count: &mut usize,
) -> Result<(), SinkError> {
    if interrupt_flag.load(Ordering::SeqCst) {
        return Err(SinkError::Interrupted);
    }
    if out.is_broken() {
        return Err(SinkError::BrokenPipe);
    }
    if depth > MAX_FS_DEPTH || opts.max_level.is_some_and(|max| depth > max) {
        return Ok(());
    }
    if !path.starts_with(&sandbox.root) || sandbox.is_protected_db_path(path) {
        return Ok(());
    }

    let Ok(read_dir) = fs::read_dir(path) else {
        return Ok(());
    };

    let mut entries: Vec<(String, std::path::PathBuf, bool)> = Vec::new();
    for item in read_dir.flatten() {
        if interrupt_flag.load(Ordering::SeqCst) {
            return Err(SinkError::Interrupted);
        }
        let name = item.file_name().to_string_lossy().into_owned();
        if name.eq_ignore_ascii_case(".git") {
            continue;
        }
        if !opts.show_all && name.starts_with('.') {
            continue;
        }
        let child_path = item.path();
        if !child_path.starts_with(&sandbox.root) || sandbox.is_protected_db_path(&child_path) {
            continue;
        }
        let Ok(meta) = fs::symlink_metadata(&child_path) else {
            continue;
        };
        if meta.file_type().is_symlink() {
            continue;
        }
        let is_dir = meta.is_dir();
        if opts.dirs_only && !is_dir {
            continue;
        }
        entries.push((name, child_path, is_dir));
    }

    entries.sort_by(|a, b| a.0.cmp(&b.0));

    let total = entries.len();
    for (idx, (name, child_path, is_dir)) in entries.into_iter().enumerate() {
        let is_last = idx + 1 == total;
        let connector = if is_last { "└── " } else { "├── " };
        out.write_line(&format!("{prefix}{connector}{name}"))?;

        if is_dir {
            *dir_count += 1;
            let child_prefix = if is_last {
                format!("{prefix}    ")
            } else {
                format!("{prefix}│   ")
            };
            tree_visit_dir(
                &child_path,
                &child_prefix,
                depth + 1,
                opts,
                sandbox,
                interrupt_flag,
                out,
                dir_count,
                file_count,
            )?;
        } else {
            *file_count += 1;
        }
    }

    Ok(())
}

pub fn run_file(
    args: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
) -> (i32, String, String) {
    let mut brief = false;
    let mut mime = false;
    let mut targets = Vec::new();
    let mut end_of_opts = false;

    for arg in args {
        if !end_of_opts && arg == "--" {
            end_of_opts = true;
            continue;
        }
        if !end_of_opts && arg.starts_with("--") {
            match arg.as_str() {
                "--brief" => brief = true,
                "--mime-type" => mime = true,
                _ => return (2, String::new(), format!("file: unknown option '{arg}'\n")),
            }
            continue;
        }
        if !end_of_opts && arg.starts_with('-') && arg.len() > 1 {
            for ch in arg[1..].chars() {
                match ch {
                    'b' => brief = true,
                    'i' => mime = true,
                    other => return (2, String::new(), format!("file: unknown option '-{other}'\n")),
                }
            }
            continue;
        }
        targets.push(arg.clone());
    }

    if targets.is_empty() {
        return (2, String::new(), "file: missing file operand\n".to_string());
    }

    let mut out = String::new();
    let mut err = String::new();
    let mut exit_code = 0;

    for raw in &targets {
        if interrupt_flag.load(Ordering::SeqCst) {
            return (130, out, "Interrupted\n".to_string());
        }
        let (desc, mime_type) = if raw == "-" {
            let bytes = stdin.as_bytes();
            let peek = &bytes[..bytes.len().min(FILE_PEEK_BYTES)];
            classify_bytes(peek, Some(bytes))
        } else {
            let resolved = match sandbox.resolve_path(cwd, raw) {
                Ok(p) => p,
                Err(e) => {
                    err.push_str(&format!("file: {e}\n"));
                    exit_code = 1;
                    continue;
                }
            };
            let meta = match fs::symlink_metadata(&resolved) {
                Ok(m) => m,
                Err(e) => {
                    err.push_str(&format!("file: {raw}: {e}\n"));
                    exit_code = 1;
                    continue;
                }
            };
            if meta.is_dir() {
                ("directory", "inode/directory")
            } else if meta.file_type().is_symlink() {
                ("symbolic link", "inode/symlink")
            } else {
                let mut f = match File::open(&resolved) {
                    Ok(f) => f,
                    Err(e) => {
                        err.push_str(&format!("file: {raw}: {e}\n"));
                        exit_code = 1;
                        continue;
                    }
                };
                let mut buf = vec![0u8; FILE_PEEK_BYTES];
                let n = match f.read(&mut buf) {
                    Ok(n) => n,
                    Err(e) => {
                        err.push_str(&format!("file: {raw}: {e}\n"));
                        exit_code = 1;
                        continue;
                    }
                };
                buf.truncate(n);
                let full_opt = if meta.len() <= MAX_JSON_INSPECT_BYTES
                    && looks_like_json_prefix(&buf)
                {
                    fs::read(&resolved).ok()
                } else {
                    None
                };
                classify_bytes(&buf, full_opt.as_deref())
            }
        };

        let label = if mime { mime_type } else { desc };
        if brief {
            out.push_str(&format!("{label}\n"));
        } else {
            out.push_str(&format!("{raw}: {label}\n"));
        }
    }

    (exit_code, out, err)
}

fn looks_like_json_prefix(buf: &[u8]) -> bool {
    let trimmed = buf
        .iter()
        .copied()
        .find(|b| !b.is_ascii_whitespace());
    matches!(trimmed, Some(b'{' | b'['))
}

fn classify_bytes(peek: &[u8], full_for_json: Option<&[u8]>) -> (&'static str, &'static str) {
    if peek.is_empty() {
        return ("empty", "inode/x-empty");
    }

    if peek.starts_with(b"\x89PNG\r\n\x1a\n") {
        return ("PNG image data", "image/png");
    }
    if peek.starts_with(b"\xff\xd8\xff") {
        return ("JPEG image data", "image/jpeg");
    }
    if peek.starts_with(b"GIF87a") || peek.starts_with(b"GIF89a") {
        return ("GIF image data", "image/gif");
    }
    if peek.len() >= 12 && &peek[0..4] == b"RIFF" && &peek[8..12] == b"WEBP" {
        return ("WebP image data", "image/webp");
    }
    if peek.starts_with(b"%PDF-") {
        return ("PDF document", "application/pdf");
    }
    if peek.starts_with(b"PK\x03\x04")
        || peek.starts_with(b"PK\x05\x06")
        || peek.starts_with(b"PK\x07\x08")
    {
        return ("Zip archive data", "application/zip");
    }
    if peek.starts_with(b"\x1f\x8b") {
        return ("gzip compressed data", "application/gzip");
    }
    if peek.starts_with(b"\0asm") {
        return ("WebAssembly (wasm) binary module", "application/wasm");
    }
    if peek.len() >= 4
        && matches!(
            &peek[0..4],
            [0xFE, 0xED, 0xFA, 0xCE]
                | [0xCE, 0xFA, 0xED, 0xFE]
                | [0xFE, 0xED, 0xFA, 0xCF]
                | [0xCF, 0xFA, 0xED, 0xFE]
                | [0xCA, 0xFE, 0xBA, 0xBE]
                | [0xBE, 0xBA, 0xFE, 0xCA]
        )
    {
        return ("Mach-O binary", "application/x-mach-binary");
    }
    if peek.starts_with(b"SQLite format 3\0") {
        return ("SQLite 3.x database", "application/x-sqlite3");
    }
    if peek.starts_with(b"\x7fELF") {
        return ("ELF binary", "application/x-executable");
    }

    if peek.contains(&0) {
        return ("data", "application/octet-stream");
    }

    // Trim any incomplete trailing UTF-8 sequence if `peek` reached the 8 KiB boundary.
    let valid_slice = trim_incomplete_utf8_tail(peek);
    let Ok(text) = std::str::from_utf8(valid_slice) else {
        return ("data", "application/octet-stream");
    };

    let has_binary_ctrl = text.bytes().any(|b| {
        b < 0x20 && !matches!(b, b'\t' | b'\n' | b'\r' | 0x0c | 0x1b | 0x08)
    });
    if has_binary_ctrl {
        return ("data", "application/octet-stream");
    }

    if let Some(full) = full_for_json {
        if let Ok(full_str) = std::str::from_utf8(full) {
            let trimmed = full_str.trim();
            if (trimmed.starts_with('{') || trimmed.starts_with('['))
                && serde_json::from_str::<serde_json::Value>(trimmed).is_ok()
            {
                return ("JSON text data", "application/json");
            }
        }
    }

    if valid_slice.iter().all(|b| *b < 0x80) {
        ("ASCII text", "text/plain")
    } else {
        ("UTF-8 Unicode text", "text/plain")
    }
}

fn trim_incomplete_utf8_tail(bytes: &[u8]) -> &[u8] {
    if bytes.len() < FILE_PEEK_BYTES {
        return bytes;
    }
    let mut end = bytes.len();
    // Walk back at most 3 continuation bytes or a truncated leading byte.
    let min_end = end.saturating_sub(4);
    while end > min_end && std::str::from_utf8(&bytes[..end]).is_err() {
        end -= 1;
    }
    if std::str::from_utf8(&bytes[..end]).is_ok() {
        &bytes[..end]
    } else {
        bytes
    }
}
