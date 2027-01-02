//! Pure-Rust built-in POSIX utilities, coreutils, `jq`, `rg`, and `docker` stub.

use std::collections::{BTreeMap, HashSet};
use std::fmt::Write as FmtWrite;
use std::fs::{self, OpenOptions};
use std::io::{BufReader, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

use chrono::format::{Item, StrftimeItems};
use chrono::{DateTime, Utc};

use crate::eval::StdinCursor;
use crate::jq;
use crate::output::{
    floor_char_boundary, read_bounded_line, read_file_bounded, trim_incomplete_utf8_tail,
    BoundedStringSink, OutputSink, ReadBoundedError, SinkError, TailLinesSink, WcCountingSink,
    MAX_OUTPUT_BYTES, MAX_READ_FILE_BYTES,
};
use crate::pager::{self, PagerRequest};
use crate::parser::is_valid_assignment_name;
use crate::sandbox::SandboxPolicy;
use crate::search;

pub const EXTERNAL_DELEGATED_CMDS: &[&str] = &[
    "git",
    "bun",
    "node",
    "bunx",
    "npx",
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
    "omp",
    "ssh",
    "ssh-keygen",
    "curl",
    "varbor",
    "paradev",
    "superset",
];

pub const BUILTIN_CMDS: &[&str] = &[
    "pwd",
    "cd",
    "ls",
    "cat",
    "head",
    "tail",
    "less",
    "more",
    "cp",
    "mv",
    "rm",
    "mkdir",
    "touch",
    "echo",
    "printf",
    "read",
    "env",
    "export",
    "unset",
    "set",
    "wc",
    "sort",
    "uniq",
    "tr",
    "cut",
    "basename",
    "dirname",
    "realpath",
    "stat",
    "seq",
    "grep",
    "find",
    "which",
    "uname",
    "date",
    "true",
    "false",
    "clear",
    "help",
    "rg",
    "jq",
    "rtk",
    "docker",
    "docker-compose",
    "command",
    "break",
    "continue",
    "xargs",
    "timeout",
    "sleep",
    "tee",
    "test",
    "[",
    "diff",
    "sed",
    "awk",
    "sha256sum",
    "shasum",
    "base64",
    "nl",
    "tac",
    "rev",
    "paste",
    "comm",
    "du",
    "tree",
    "file",
];

pub fn is_builtin(cmd: &str) -> bool {
    BUILTIN_CMDS.contains(&cmd)
}

pub fn is_external_delegated(cmd: &str) -> bool {
    EXTERNAL_DELEGATED_CMDS.contains(&cmd)
}

pub struct BuiltinContext<'a> {
    pub cwd: &'a mut PathBuf,
    pub sandbox: &'a SandboxPolicy,
    pub env: &'a mut BTreeMap<String, String>,
    pub scoped_env: &'a BTreeMap<String, String>,
    pub stdin: &'a str,
    pub interrupt_flag: &'a AtomicBool,
    pub stdout_is_tty: bool,
    pub has_stdin_input: bool,
    pub pending_pager: &'a mut Option<PagerRequest>,
    pub stdout_sink: Option<&'a mut dyn OutputSink>,
}

pub fn execute_builtin(
    cmd: &str,
    args: &[String],
    ctx: &mut BuiltinContext<'_>,
) -> (i32, String, String) {
    match cmd {
        "pwd" => (0, format!("{}\n", ctx.cwd.display()), String::new()),
        "cd" => cmd_cd(args, ctx.cwd, ctx.sandbox, ctx.env),
        "ls" => cmd_ls(
            args,
            ctx.cwd,
            ctx.sandbox,
            ctx.stdout_is_tty,
            ctx.interrupt_flag,
            ctx.stdout_sink.take(),
        ),
        "cat" => cmd_cat(
            args,
            ctx.stdin,
            ctx.cwd,
            ctx.sandbox,
            ctx.interrupt_flag,
            ctx.stdout_sink.take(),
        ),
        "head" => cmd_head(
            args,
            ctx.stdin,
            ctx.cwd,
            ctx.sandbox,
            ctx.interrupt_flag,
            ctx.stdout_sink.take(),
        ),
        "tail" => cmd_tail(
            args,
            ctx.stdin,
            ctx.cwd,
            ctx.sandbox,
            ctx.interrupt_flag,
            ctx.stdout_sink.take(),
        ),
        "less" | "more" => pager::run_less_or_more(cmd, args, ctx),
        "cp" => cmd_cp(args, ctx.cwd, ctx.sandbox, ctx.interrupt_flag),
        "mv" => cmd_mv(args, ctx.cwd, ctx.sandbox),
        "rm" => cmd_rm(args, ctx.cwd, ctx.sandbox, ctx.interrupt_flag),
        "mkdir" => cmd_mkdir(args, ctx.cwd, ctx.sandbox),
        "touch" => cmd_touch(args, ctx.cwd, ctx.sandbox),
        "echo" => cmd_echo(args),
        "printf" => cmd_printf(args),
        "read" => cmd_read_with_cursor(args, Some(ctx.scoped_env), ctx.env, ctx.stdin, None),
        "env" => cmd_env(ctx.scoped_env),
        "export" => cmd_export(args, ctx.env),
        "unset" => cmd_unset(args, ctx.env),
        "wc" => cmd_wc(
            args,
            ctx.stdin,
            ctx.cwd,
            ctx.sandbox,
            ctx.interrupt_flag,
            ctx.stdout_sink.take(),
        ),
        "sort" => cmd_sort(args, ctx.stdin, ctx.cwd, ctx.sandbox),
        "uniq" => cmd_uniq(args, ctx.stdin, ctx.cwd, ctx.sandbox),
        "tr" => cmd_tr(args, ctx.stdin, ctx.stdout_sink.take()),
        "cut" => cmd_cut(
            args,
            ctx.stdin,
            ctx.cwd,
            ctx.sandbox,
            ctx.interrupt_flag,
            ctx.stdout_sink.take(),
        ),
        "basename" => cmd_basename(args),
        "dirname" => cmd_dirname(args),
        "realpath" => cmd_realpath(args, ctx.cwd, ctx.sandbox),
        "stat" => cmd_stat(args, ctx.cwd, ctx.sandbox),
        "seq" => cmd_seq(args, ctx.interrupt_flag, ctx.stdout_sink.take()),
        "grep" => {
            if let Some(sink) = ctx.stdout_sink.take() {
                let (code, err) =
                    search::run_grep_to_sink(args, ctx.stdin, ctx.cwd, ctx.sandbox, ctx.interrupt_flag, sink);
                (code, String::new(), err)
            } else {
                search::run_grep(args, ctx.stdin, ctx.cwd, ctx.sandbox, ctx.interrupt_flag)
            }
        }
        "find" => {
            if let Some(sink) = ctx.stdout_sink.take() {
                let (code, err) =
                    search::run_find_to_sink(args, ctx.cwd, ctx.sandbox, ctx.interrupt_flag, sink);
                (code, String::new(), err)
            } else {
                search::run_find(args, ctx.cwd, ctx.sandbox, ctx.interrupt_flag)
            }
        }
        "which" => cmd_which(args),
        "uname" => cmd_uname(args),
        "date" => cmd_date(args),
        "true" => (0, String::new(), String::new()),
        "false" => (1, String::new(), String::new()),
        "clear" => (0, "\x1b[2J\x1b[H".to_string(), String::new()),
        "help" => cmd_help(args),
        "rg" => {
            if let Some(sink) = ctx.stdout_sink.take() {
                let (code, err) =
                    search::run_rg_to_sink(args, ctx.stdin, ctx.cwd, ctx.sandbox, ctx.interrupt_flag, sink);
                (code, String::new(), err)
            } else {
                search::run_rg(args, ctx.stdin, ctx.cwd, ctx.sandbox, ctx.interrupt_flag)
            }
        }
        "jq" => jq::run_jq(args, ctx.stdin, ctx.cwd, ctx.sandbox, ctx.interrupt_flag),
        "rtk" => crate::rtk::cmd_rtk(args, None),
        "docker" | "docker-compose" => cmd_docker_stub(cmd),
        "tee" => cmd_tee(args, ctx.stdin, ctx.cwd, ctx.sandbox),
        "test" => cmd_test(args, false, ctx.cwd, ctx.sandbox),
        "[" => cmd_test(args, true, ctx.cwd, ctx.sandbox),
        "diff" => crate::diff::run_diff(args, ctx.stdin, ctx.cwd, ctx.sandbox, ctx.interrupt_flag),
        "sed" => crate::sed::run_sed(args, ctx.stdin, ctx.cwd, ctx.sandbox, ctx.interrupt_flag),
        "awk" => crate::awk::run_awk(args, ctx.stdin, ctx.cwd, ctx.sandbox, ctx.interrupt_flag),
        "sleep" => cmd_sleep(args, ctx.interrupt_flag),
        "sha256sum" => crate::crypto_utils::run_sha256sum(
            args,
            ctx.stdin,
            ctx.cwd,
            ctx.sandbox,
            ctx.interrupt_flag,
        ),
        "shasum" => crate::crypto_utils::run_shasum(
            args,
            ctx.stdin,
            ctx.cwd,
            ctx.sandbox,
            ctx.interrupt_flag,
        ),
        "base64" => crate::crypto_utils::run_base64(
            args,
            ctx.stdin,
            ctx.cwd,
            ctx.sandbox,
            ctx.interrupt_flag,
        ),
        "nl" => crate::text_utils::run_nl(
            args,
            ctx.stdin,
            ctx.cwd,
            ctx.sandbox,
            ctx.interrupt_flag,
        ),
        "tac" => crate::text_utils::run_tac(
            args,
            ctx.stdin,
            ctx.cwd,
            ctx.sandbox,
            ctx.interrupt_flag,
        ),
        "rev" => crate::text_utils::run_rev(
            args,
            ctx.stdin,
            ctx.cwd,
            ctx.sandbox,
            ctx.interrupt_flag,
        ),
        "paste" => crate::text_utils::run_paste(
            args,
            ctx.stdin,
            ctx.cwd,
            ctx.sandbox,
            ctx.interrupt_flag,
        ),
        "comm" => crate::text_utils::run_comm(
            args,
            ctx.stdin,
            ctx.cwd,
            ctx.sandbox,
            ctx.interrupt_flag,
        ),
        "du" => crate::fs_utils::run_du(args, ctx.cwd, ctx.sandbox, ctx.interrupt_flag),
        "tree" => {
            if let Some(sink) = ctx.stdout_sink.take() {
                let (code, err) =
                    crate::fs_utils::run_tree_to_sink(args, ctx.cwd, ctx.sandbox, ctx.interrupt_flag, sink);
                (code, String::new(), err)
            } else {
                crate::fs_utils::run_tree(args, ctx.cwd, ctx.sandbox, ctx.interrupt_flag)
            }
        }
        "file" => crate::fs_utils::run_file(
            args,
            ctx.stdin,
            ctx.cwd,
            ctx.sandbox,
            ctx.interrupt_flag,
        ),
        _ => (127, String::new(), format!("{cmd}: command not found\n")),
    }
}

fn cmd_cd(
    args: &[String],
    cwd: &mut PathBuf,
    sandbox: &SandboxPolicy,
    env: &mut BTreeMap<String, String>,
) -> (i32, String, String) {
    let mut print_dir = false;
    let target = match args.first().map(String::as_str) {
        None => match env.get("HOME") {
            Some(home) => home.clone(),
            None => return (1, String::new(), "cd: HOME not set\n".to_string()),
        },
        Some("-") => match env.get("OLDPWD") {
            Some(old) => {
                print_dir = true;
                old.clone()
            }
            None => return (1, String::new(), "cd: OLDPWD not set\n".to_string()),
        },
        Some("~") => match env.get("HOME") {
            Some(home) => home.clone(),
            None => return (1, String::new(), "cd: HOME not set\n".to_string()),
        },
        Some(raw) if raw.starts_with("~/") => match env.get("HOME") {
            Some(home) => format!("{home}/{}", &raw[2..]),
            None => return (1, String::new(), "cd: HOME not set\n".to_string()),
        },
        Some(raw) => raw.to_string(),
    };

    let resolved = match sandbox.resolve_path(cwd, &target) {
        Ok(p) => p,
        Err(err) => return (1, String::new(), format!("cd: {err}\n")),
    };
    if !resolved.exists() {
        return (
            1,
            String::new(),
            format!("cd: {target}: No such file or directory\n"),
        );
    }
    if !resolved.is_dir() {
        return (1, String::new(), format!("cd: {target}: Not a directory\n"));
    }

    let old_pwd = cwd.to_string_lossy().into_owned();
    let new_pwd = resolved.to_string_lossy().into_owned();
    env.insert("OLDPWD".to_string(), old_pwd);
    env.insert("PWD".to_string(), new_pwd.clone());
    *cwd = resolved;

    let out = if print_dir {
        format!("{new_pwd}\n")
    } else {
        String::new()
    };
    (0, out, String::new())
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum LsSortMode {
    Name,
    Mtime,
    Size,
}

#[derive(Clone, Copy)]
struct LsOpts {
    long_fmt: bool,
    show_all: bool,
    one_per_line: bool,
    recursive: bool,
    human_readable: bool,
    reverse: bool,
    sort_mode: LsSortMode,
    dir_itself: bool,
    classify: bool,
}

fn cmd_ls(
    args: &[String],
    cwd: &Path,
    sandbox: &SandboxPolicy,
    stdout_is_tty: bool,
    interrupt_flag: &AtomicBool,
    stdout_sink: Option<&mut dyn OutputSink>,
) -> (i32, String, String) {
    let mut opts = LsOpts {
        long_fmt: false,
        show_all: false,
        one_per_line: !stdout_is_tty,
        recursive: false,
        human_readable: false,
        reverse: false,
        sort_mode: LsSortMode::Name,
        dir_itself: false,
        classify: false,
    };
    let mut targets = Vec::new();
    let mut end_of_opts = false;

    for arg in args {
        if !end_of_opts && arg == "--" {
            end_of_opts = true;
            continue;
        }
        if !end_of_opts && arg.starts_with("--") {
            match arg.as_str() {
                "--all" => opts.show_all = true,
                "--human-readable" => opts.human_readable = true,
                "--reverse" => opts.reverse = true,
                "--recursive" => opts.recursive = true,
                "--directory" => opts.dir_itself = true,
                "--classify" => opts.classify = true,
                _ => {
                    return (
                        1,
                        String::new(),
                        format!("ls: unrecognized option '{arg}'\n"),
                    );
                }
            }
            continue;
        }
        if !end_of_opts && arg.starts_with('-') && arg.len() > 1 {
            for ch in arg[1..].chars() {
                match ch {
                    'l' => opts.long_fmt = true,
                    'a' => opts.show_all = true,
                    '1' => opts.one_per_line = true,
                    'C' => opts.one_per_line = false,
                    'R' => opts.recursive = true,
                    'h' => opts.human_readable = true,
                    'r' => opts.reverse = true,
                    't' => opts.sort_mode = LsSortMode::Mtime,
                    'S' => opts.sort_mode = LsSortMode::Size,
                    'd' => opts.dir_itself = true,
                    'F' => opts.classify = true,
                    _ => return (1, String::new(), format!("ls: invalid option -- '{ch}'\n")),
                }
            }
            continue;
        }
        targets.push(arg.clone());
    }

    if targets.is_empty() {
        targets.push(".".to_string());
    }

    let mut local_sink = if stdout_sink.is_none() {
        Some(BoundedStringSink::default_bounded())
    } else {
        None
    };
    let out_sink: &mut dyn OutputSink = match stdout_sink {
        Some(s) => s,
        None => local_sink.as_mut().unwrap(),
    };

    let mut err_out = String::new();
    let mut exit_code = 0;
    let multi = targets.len() > 1;

    let finish = |code: i32,
                  err: String,
                  local: Option<BoundedStringSink>|
     -> (i32, String, String) {
        let out_str = local.map(BoundedStringSink::take_string).unwrap_or_default();
        (code, out_str, err)
    };

    let handle_sink_err = |e: SinkError,
                           err: &mut String,
                           local: Option<BoundedStringSink>|
     -> (i32, String, String) {
        match e {
            SinkError::Interrupted => finish(130, "Interrupted\n".to_string(), local),
            SinkError::BrokenPipe => finish(141, err.clone(), local),
            SinkError::LimitReached {
                bytes_cap,
                lines_cap,
            } => {
                err.push_str(&format!(
                    "ls: output truncated at {bytes_cap} bytes / {lines_cap} lines\n"
                ));
                finish(1, err.clone(), local)
            }
        }
    };

    if opts.dir_itself {
        let mut items: Vec<(String, Option<fs::Metadata>)> = Vec::new();
        for raw in &targets {
            let path = match sandbox.resolve_path(cwd, raw) {
                Ok(p) => p,
                Err(err) => {
                    err_out.push_str(&format!("ls: {err}\n"));
                    exit_code = 1;
                    continue;
                }
            };
            match fs::symlink_metadata(&path) {
                Ok(meta) => items.push((raw.clone(), Some(meta))),
                Err(_) => {
                    err_out.push_str(&format!("ls: {raw}: No such file or directory\n"));
                    exit_code = 1;
                }
            }
        }
        sort_ls_items(&mut items, opts);
        if let Err(e) = emit_ls_items(&items, opts, out_sink) {
            return handle_sink_err(e, &mut err_out, local_sink);
        }
        return finish(exit_code, err_out, local_sink);
    }

    let mut printed_section = false;
    for raw in &targets {
        if interrupt_flag.load(Ordering::SeqCst) {
            return finish(130, "Interrupted\n".to_string(), local_sink);
        }
        if out_sink.is_broken() {
            return finish(141, err_out, local_sink);
        }
        let path = match sandbox.resolve_path(cwd, raw) {
            Ok(p) => p,
            Err(err) => {
                err_out.push_str(&format!("ls: {err}\n"));
                exit_code = 1;
                continue;
            }
        };
        let Ok(meta) = fs::symlink_metadata(&path) else {
            err_out.push_str(&format!("ls: {raw}: No such file or directory\n"));
            exit_code = 1;
            continue;
        };

        if !meta.is_dir() {
            if let Err(e) = out_sink.write_line(&format_ls_entry(raw, Some(&meta), opts)) {
                return handle_sink_err(e, &mut err_out, local_sink);
            }
            printed_section = true;
            continue;
        }

        if let Err(e) = ls_dir_visit(
            &path,
            raw,
            multi || opts.recursive,
            opts,
            sandbox,
            interrupt_flag,
            &mut printed_section,
            out_sink,
            &mut err_out,
            &mut exit_code,
        ) {
            return handle_sink_err(e, &mut err_out, local_sink);
        }
    }

    finish(exit_code, err_out, local_sink)
}

#[allow(clippy::too_many_arguments)]
fn ls_dir_visit(
    path: &Path,
    display: &str,
    show_header: bool,
    opts: LsOpts,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
    printed_section: &mut bool,
    out: &mut dyn OutputSink,
    err_out: &mut String,
    exit_code: &mut i32,
) -> Result<(), SinkError> {
    if interrupt_flag.load(Ordering::SeqCst) {
        return Err(SinkError::Interrupted);
    }
    if out.is_broken() {
        return Err(SinkError::BrokenPipe);
    }
    if !path.starts_with(&sandbox.root) || sandbox.is_protected_db_path(path) {
        return Ok(());
    }

    let Ok(read_dir) = fs::read_dir(path) else {
        err_out.push_str(&format!("ls: {display}: Permission denied\n"));
        *exit_code = 1;
        return Ok(());
    };

    if *printed_section {
        out.write_str("\n")?;
    }
    if show_header {
        out.write_line(&format!("{display}:"))?;
    }
    *printed_section = true;

    let mut entries: Vec<(String, PathBuf, Option<fs::Metadata>)> = read_dir
        .filter_map(Result::ok)
        .filter_map(|e| {
            let name = e.file_name().to_string_lossy().into_owned();
            let p = e.path();
            if (!opts.show_all && name.starts_with('.')) || sandbox.is_protected_db_path(&p) {
                return None;
            }
            let meta = fs::symlink_metadata(&p).ok();
            Some((name, p, meta))
        })
        .collect();

    let mut items: Vec<(String, Option<fs::Metadata>)> = Vec::new();
    if opts.show_all {
        items.push((".".to_string(), fs::symlink_metadata(path).ok()));
        if let Some(parent) = path.parent().filter(|p| p.starts_with(&sandbox.root)) {
            items.push(("..".to_string(), fs::symlink_metadata(parent).ok()));
        }
    }
    for (name, _, meta) in &entries {
        items.push((name.clone(), meta.clone()));
    }

    sort_ls_items(&mut items, opts);
    emit_ls_items(&items, opts, out)?;

    if opts.recursive {
        entries.sort_by(|a, b| a.0.cmp(&b.0));
        if opts.reverse {
            entries.reverse();
        }
        for (name, p, meta) in entries {
            let Some(m) = meta else {
                continue;
            };
            if !m.file_type().is_symlink() && m.is_dir() && p.starts_with(&sandbox.root) {
                let child_disp = if display == "/" {
                    format!("/{name}")
                } else {
                    format!("{}/{name}", display.trim_end_matches('/'))
                };
                ls_dir_visit(
                    &p,
                    &child_disp,
                    true,
                    opts,
                    sandbox,
                    interrupt_flag,
                    printed_section,
                    out,
                    err_out,
                    exit_code,
                )?;
            }
        }
    }

    Ok(())
}

fn sort_ls_items(items: &mut [(String, Option<fs::Metadata>)], opts: LsOpts) {
    items.sort_by(|(na, ma), (nb, mb)| {
        let ord = match opts.sort_mode {
            LsSortMode::Name => na.cmp(nb),
            LsSortMode::Mtime => {
                let ta = ma.as_ref().and_then(|m| m.modified().ok());
                let tb = mb.as_ref().and_then(|m| m.modified().ok());
                tb.cmp(&ta).then_with(|| na.cmp(nb))
            }
            LsSortMode::Size => {
                let sa = ma.as_ref().map(|m| m.len()).unwrap_or(0);
                let sb = mb.as_ref().map(|m| m.len()).unwrap_or(0);
                sb.cmp(&sa).then_with(|| na.cmp(nb))
            }
        };
        if opts.reverse {
            ord.reverse()
        } else {
            ord
        }
    });
}

fn emit_ls_items(
    items: &[(String, Option<fs::Metadata>)],
    opts: LsOpts,
    out: &mut dyn OutputSink,
) -> Result<(), SinkError> {
    if opts.long_fmt || opts.one_per_line {
        for (name, meta) in items {
            out.write_line(&format_ls_entry(name, meta.as_ref(), opts))?;
        }
    } else if !items.is_empty() {
        let names: Vec<String> = items
            .iter()
            .map(|(name, meta)| format_ls_entry(name, meta.as_ref(), opts))
            .collect();
        out.write_line(&names.join("  "))?;
    }
    Ok(())
}

fn format_human_size(bytes: u64) -> String {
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
        format!("{:.0}{unit}", val)
    }
}

fn format_ls_entry(name: &str, meta_opt: Option<&fs::Metadata>, opts: LsOpts) -> String {
    let suffix = if opts.classify {
        if let Some(meta) = meta_opt {
            if meta.file_type().is_symlink() {
                "@"
            } else if meta.is_dir() {
                "/"
            } else {
                ""
            }
        } else {
            ""
        }
    } else {
        ""
    };
    if !opts.long_fmt {
        return format!("{name}{suffix}");
    }
    let Some(meta) = meta_opt else {
        return format!("{name}{suffix}");
    };
    let kind = if meta.is_dir() {
        'd'
    } else if meta.file_type().is_symlink() {
        'l'
    } else {
        '-'
    };
    let perms = format_unix_perms(meta);
    let size_str = if opts.human_readable {
        format!("{:>6}", format_human_size(meta.len()))
    } else {
        format!("{:>8}", meta.len())
    };
    let mtime = meta
        .modified()
        .ok()
        .map(|t| {
            let dt: DateTime<Utc> = t.into();
            dt.format("%b %e %H:%M").to_string()
        })
        .unwrap_or_else(|| "Jan  1 00:00".to_string());
    format!("{kind}{perms} {size_str} {mtime} {name}{suffix}")
}

#[cfg(unix)]
fn format_unix_perms(meta: &fs::Metadata) -> String {
    use std::os::unix::fs::PermissionsExt;
    let mode = meta.permissions().mode();
    let mut s = String::with_capacity(9);
    for shift in [6, 3, 0] {
        let bits = (mode >> shift) & 0o7;
        s.push(if (bits & 4) != 0 { 'r' } else { '-' });
        s.push(if (bits & 2) != 0 { 'w' } else { '-' });
        s.push(if (bits & 1) != 0 { 'x' } else { '-' });
    }
    s
}

#[cfg(not(unix))]
fn format_unix_perms(meta: &fs::Metadata) -> String {
    if meta.permissions().readonly() {
        "r--r--r--".to_string()
    } else {
        "rw-r--r--".to_string()
    }
}

fn read_inputs(
    files: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
    cmd_name: &str,
) -> (i32, Vec<(String, String)>, String) {
    if files.is_empty() {
        if stdin.len() as u64 > MAX_READ_FILE_BYTES {
            return (
                1,
                Vec::new(),
                format!(
                    "{cmd_name}: stdin exceeds maximum size ({MAX_READ_FILE_BYTES} bytes)\n"
                ),
            );
        }
        return (0, vec![("-".to_string(), stdin.to_string())], String::new());
    }

    let mut items = Vec::new();
    let mut err_out = String::new();
    let mut code = 0;
    let mut cumulative_bytes: u64 = 0;

    for raw in files {
        if raw == "-" {
            cumulative_bytes = cumulative_bytes.saturating_add(stdin.len() as u64);
            if cumulative_bytes > MAX_READ_FILE_BYTES {
                err_out.push_str(&format!(
                    "{cmd_name}: input exceeds maximum size ({MAX_READ_FILE_BYTES} bytes)\n"
                ));
                return (1, items, err_out);
            }
            items.push(("-".to_string(), stdin.to_string()));
            continue;
        }
        let path = match sandbox.resolve_path(cwd, raw) {
            Ok(p) => p,
            Err(err) => {
                err_out.push_str(&format!("{cmd_name}: {err}\n"));
                code = 1;
                continue;
            }
        };
        match read_file_bounded(&path, MAX_READ_FILE_BYTES) {
            Ok(bytes) => {
                cumulative_bytes = cumulative_bytes.saturating_add(bytes.len() as u64);
                if cumulative_bytes > MAX_READ_FILE_BYTES {
                    err_out.push_str(&format!(
                        "{cmd_name}: {raw}: cumulative input exceeds maximum size ({MAX_READ_FILE_BYTES} bytes)\n"
                    ));
                    return (1, items, err_out);
                }
                items.push((raw.clone(), String::from_utf8_lossy(&bytes).into_owned()));
            }
            Err(ReadBoundedError::IsDirectory) => {
                err_out.push_str(&format!("{cmd_name}: {raw}: Is a directory\n"));
                code = 1;
            }
            Err(ReadBoundedError::TooLarge(_)) => {
                err_out.push_str(&format!(
                    "{cmd_name}: {raw}: input exceeds maximum size ({MAX_READ_FILE_BYTES} bytes)\n"
                ));
                code = 1;
            }
            Err(ReadBoundedError::Io(err)) => {
                err_out.push_str(&format!("{cmd_name}: {raw}: {err}\n"));
                code = 1;
            }
        }
    }

    (code, items, err_out)
}

fn stream_reader_utf8_chunks<R: Read>(
    reader: &mut R,
    sink: &mut dyn OutputSink,
    interrupt_flag: &AtomicBool,
) -> Result<(), Result<SinkError, std::io::Error>> {
    let mut buf = [0u8; 64 * 1024];
    let mut carry = [0u8; 4];
    let mut carry_len = 0usize;

    loop {
        if interrupt_flag.load(Ordering::SeqCst) {
            return Err(Ok(SinkError::Interrupted));
        }
        if sink.is_broken() {
            return Err(Ok(SinkError::BrokenPipe));
        }
        let n = match reader.read(&mut buf[carry_len..]) {
            Ok(n) => n,
            Err(e) => return Err(Err(e)),
        };
        if n == 0 {
            if carry_len > 0 {
                let s = String::from_utf8_lossy(&carry[..carry_len]);
                if let Err(e) = sink.write_str(&s) {
                    return Err(Ok(e));
                }
            }
            return Ok(());
        }
        if carry_len > 0 {
            // Move carry bytes into the front of buf? We read into buf[carry_len..], so copy carry into buf[..carry_len].
            buf[..carry_len].copy_from_slice(&carry[..carry_len]);
        }
        let total = carry_len + n;
        let valid_slice = trim_incomplete_utf8_tail(&buf[..total]);
        let rem = total - valid_slice.len();
        if rem > 0 && rem <= 4 {
            carry[..rem].copy_from_slice(&buf[valid_slice.len()..total]);
            carry_len = rem;
        } else {
            carry_len = 0;
        }
        let text = String::from_utf8_lossy(valid_slice);
        if let Err(e) = sink.write_str(&text) {
            return Err(Ok(e));
        }
    }
}

fn finish_sink_cmd(
    cmd: &str,
    code: i32,
    mut err_out: String,
    local_sink: Option<BoundedStringSink>,
) -> (i32, String, String) {
    let out = local_sink.map(BoundedStringSink::take_string).unwrap_or_default();
    let _ = (&cmd, &mut err_out);
    (code, out, err_out)
}

fn handle_builtin_sink_err(
    cmd: &str,
    err_kind: SinkError,
    mut err_out: String,
    local_sink: Option<BoundedStringSink>,
) -> (i32, String, String) {
    match err_kind {
        SinkError::Interrupted => {
            let out = local_sink.map(BoundedStringSink::take_string).unwrap_or_default();
            (130, out, "Interrupted\n".to_string())
        }
        SinkError::BrokenPipe => finish_sink_cmd(cmd, 141, err_out, local_sink),
        SinkError::LimitReached {
            bytes_cap,
            lines_cap,
        } => {
            if lines_cap < usize::MAX {
                err_out.push_str(&format!(
                    "{cmd}: output truncated at {bytes_cap} bytes / {lines_cap} lines\n"
                ));
            } else {
                err_out.push_str(&format!(
                    "{cmd}: output truncated at {bytes_cap} bytes\n"
                ));
            }
            finish_sink_cmd(cmd, 1, err_out, local_sink)
        }
    }
}

fn cmd_cat(
    args: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
    stdout_sink: Option<&mut dyn OutputSink>,
) -> (i32, String, String) {
    let mut number_lines = false;
    let mut files = Vec::new();
    let mut end_of_opts = false;

    for arg in args {
        if !end_of_opts && arg == "--" {
            end_of_opts = true;
            continue;
        }
        if !end_of_opts && arg == "-n" {
            number_lines = true;
            continue;
        }
        if !end_of_opts && arg.starts_with('-') && arg.len() > 1 {
            return (1, String::new(), format!("cat: invalid option '{arg}'\n"));
        }
        files.push(arg.clone());
    }

    let targets: Vec<String> = if files.is_empty() {
        vec!["-".to_string()]
    } else {
        files
    };

    let mut local_sink = if stdout_sink.is_none() {
        Some(BoundedStringSink::bytes_bounded(MAX_OUTPUT_BYTES))
    } else {
        None
    };
    let sink: &mut dyn OutputSink = match stdout_sink {
        Some(s) => s,
        None => local_sink.as_mut().unwrap(),
    };

    let mut err_out = String::new();
    let mut code = 0;
    let mut line_no = 1usize;
    let mut line_buf = Vec::with_capacity(4096);

    for raw in &targets {
        if interrupt_flag.load(Ordering::SeqCst) {
            return handle_builtin_sink_err("cat", SinkError::Interrupted, err_out, local_sink);
        }
        if sink.is_broken() {
            return handle_builtin_sink_err("cat", SinkError::BrokenPipe, err_out, local_sink);
        }

        if raw == "-" {
            if !number_lines {
                if let Err(e) = sink.write_str(stdin) {
                    return handle_builtin_sink_err("cat", e, err_out, local_sink);
                }
            } else {
                for line in stdin.split_inclusive('\n') {
                    if let Err(e) = sink.write_str(&format!("{line_no:>6}\t{line}")) {
                        return handle_builtin_sink_err("cat", e, err_out, local_sink);
                    }
                    line_no += 1;
                }
            }
            continue;
        }

        let path = match sandbox.resolve_path(cwd, raw) {
            Ok(p) => p,
            Err(err) => {
                err_out.push_str(&format!("cat: {err}\n"));
                code = 1;
                continue;
            }
        };
        if path.is_dir() {
            err_out.push_str(&format!("cat: {raw}: Is a directory\n"));
            code = 1;
            continue;
        }
        let mut file = match fs::File::open(&path) {
            Ok(f) => f,
            Err(err) => {
                err_out.push_str(&format!("cat: {raw}: {err}\n"));
                code = 1;
                continue;
            }
        };
        if !number_lines {
            if let Err(err) = stream_reader_utf8_chunks(&mut file, sink, interrupt_flag) {
                match err {
                    Ok(se) => return handle_builtin_sink_err("cat", se, err_out, local_sink),
                    Err(io_e) => {
                        err_out.push_str(&format!("cat: {raw}: {io_e}\n"));
                        code = 1;
                    }
                }
            }
        } else {
            let mut reader = BufReader::with_capacity(64 * 1024, file);
            loop {
                if interrupt_flag.load(Ordering::SeqCst) {
                    return handle_builtin_sink_err("cat", SinkError::Interrupted, err_out, local_sink);
                }
                match read_bounded_line(&mut reader, &mut line_buf, MAX_OUTPUT_BYTES) {
                    Ok(status) => {
                        if status.eof {
                            break;
                        }
                        let s = String::from_utf8_lossy(&line_buf);
                        let formatted = if status.had_newline {
                            format!("{line_no:>6}\t{s}\n")
                        } else {
                            format!("{line_no:>6}\t{s}")
                        };
                        if let Err(e) = sink.write_str(&formatted) {
                            return handle_builtin_sink_err("cat", e, err_out, local_sink);
                        }
                        line_no += 1;
                    }
                    Err(io_e) => {
                        err_out.push_str(&format!("cat: {raw}: {io_e}\n"));
                        code = 1;
                        break;
                    }
                }
            }
        }
    }

    finish_sink_cmd("cat", code, err_out, local_sink)
}

pub(crate) enum HeadTailMode {
    Lines(usize),
    Bytes(u64),
}

fn parse_scaled_count(raw: &str, cmd_name: &str, label: &str) -> Result<u64, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(format!("{cmd_name}: invalid number of {label}: '{raw}'\n"));
    }
    let (num_part, mult): (&str, u64) = match trimmed.as_bytes().last() {
        Some(b'b') => (&trimmed[..trimmed.len() - 1], 512),
        Some(b'k' | b'K') => (&trimmed[..trimmed.len() - 1], 1024),
        Some(b'm' | b'M') => (&trimmed[..trimmed.len() - 1], 1024 * 1024),
        _ => (trimmed, 1),
    };
    let base = num_part
        .parse::<u64>()
        .map_err(|_| format!("{cmd_name}: invalid number of {label}: '{raw}'\n"))?;
    base.checked_mul(mult)
        .ok_or_else(|| format!("{cmd_name}: invalid number of {label}: '{raw}'\n"))
}

pub(crate) fn parse_head_tail_args(
    args: &[String],
    cmd_name: &str,
) -> Result<(HeadTailMode, Vec<String>), String> {
    let mut mode = HeadTailMode::Lines(10);
    let mut files = Vec::new();
    let mut i = 0;
    let mut end_of_opts = false;

    while i < args.len() {
        let arg = &args[i];
        if !end_of_opts && arg == "--" {
            end_of_opts = true;
            i += 1;
            continue;
        }
        if !end_of_opts && (arg == "-n" || arg == "--lines") {
            i += 1;
            if i >= args.len() {
                return Err(format!("{cmd_name}: option requires an argument -- 'n'\n"));
            }
            let n = parse_scaled_count(&args[i], cmd_name, "lines")?;
            mode = HeadTailMode::Lines(usize::try_from(n).unwrap_or(usize::MAX));
            i += 1;
            continue;
        }
        if !end_of_opts {
            if let Some(rest) = arg.strip_prefix("--lines=") {
                let n = parse_scaled_count(rest, cmd_name, "lines")?;
                mode = HeadTailMode::Lines(usize::try_from(n).unwrap_or(usize::MAX));
                i += 1;
                continue;
            }
            if let Some(rest) = arg.strip_prefix("-n") {
                let n = parse_scaled_count(rest, cmd_name, "lines")?;
                mode = HeadTailMode::Lines(usize::try_from(n).unwrap_or(usize::MAX));
                i += 1;
                continue;
            }
        }
        if !end_of_opts && (arg == "-c" || arg == "--bytes") {
            i += 1;
            if i >= args.len() {
                return Err(format!("{cmd_name}: option requires an argument -- 'c'\n"));
            }
            let n = parse_scaled_count(&args[i], cmd_name, "bytes")?;
            mode = HeadTailMode::Bytes(n);
            i += 1;
            continue;
        }
        if !end_of_opts {
            if let Some(rest) = arg.strip_prefix("--bytes=") {
                let n = parse_scaled_count(rest, cmd_name, "bytes")?;
                mode = HeadTailMode::Bytes(n);
                i += 1;
                continue;
            }
            if let Some(rest) = arg.strip_prefix("-c") {
                let n = parse_scaled_count(rest, cmd_name, "bytes")?;
                mode = HeadTailMode::Bytes(n);
                i += 1;
                continue;
            }
        }
        if !end_of_opts && arg.starts_with("--") {
            return Err(format!("{cmd_name}: unrecognized option '{arg}'\n"));
        }
        if !end_of_opts && arg.starts_with('-') && arg.len() > 1 {
            if let Ok(n) = arg[1..].parse::<usize>() {
                mode = HeadTailMode::Lines(n);
                i += 1;
                continue;
            }
            return Err(format!("{cmd_name}: invalid option '{arg}'\n"));
        }
        files.push(arg.clone());
        i += 1;
    }

    Ok((mode, files))
}

fn read_file_tail_bytes(path: &Path, limit: u64) -> std::io::Result<Vec<u8>> {
    if limit == 0 {
        return Ok(Vec::new());
    }
    let mut file = fs::File::open(path)?;
    let file_len = file.metadata()?.len();
    let capped_limit = limit.min((MAX_OUTPUT_BYTES + 1) as u64);
    let to_read = capped_limit.min(file_len);
    if to_read == 0 {
        return Ok(Vec::new());
    }
    let offset = i64::try_from(to_read).unwrap_or(i64::MAX);
    file.seek(SeekFrom::End(-offset))?;
    let cap = usize::try_from(to_read.min(65_536)).unwrap_or(65_536);
    let mut buf = Vec::with_capacity(cap);
    file.take(to_read).read_to_end(&mut buf)?;
    Ok(buf)
}

#[allow(clippy::too_many_arguments)]
fn cmd_head_or_tail_bytes(
    files: &[String],
    limit: u64,
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
    cmd_name: &str,
    is_tail: bool,
    interrupt_flag: &AtomicBool,
    stdout_sink: Option<&mut dyn OutputSink>,
) -> (i32, String, String) {
    let targets: Vec<String> = if files.is_empty() {
        vec!["-".to_string()]
    } else {
        files.to_vec()
    };
    let multi = targets.len() > 1;
    let mut local_sink = if stdout_sink.is_none() {
        Some(BoundedStringSink::bytes_bounded(MAX_OUTPUT_BYTES))
    } else {
        None
    };
    let sink: &mut dyn OutputSink = match stdout_sink {
        Some(s) => s,
        None => local_sink.as_mut().unwrap(),
    };

    let mut err_out = String::new();
    let mut code = 0;

    for (idx, raw) in targets.iter().enumerate() {
        if interrupt_flag.load(Ordering::SeqCst) {
            return handle_builtin_sink_err(cmd_name, SinkError::Interrupted, err_out, local_sink);
        }
        if sink.is_broken() {
            return handle_builtin_sink_err(cmd_name, SinkError::BrokenPipe, err_out, local_sink);
        }
        if raw == "-" {
            let bytes = stdin.as_bytes();
            let slice = if is_tail {
                let n = usize::try_from(limit).unwrap_or(usize::MAX);
                let start = bytes.len().saturating_sub(n);
                &bytes[start..]
            } else {
                let n = usize::try_from(limit).unwrap_or(usize::MAX);
                &bytes[..bytes.len().min(n)]
            };
            if multi {
                let hdr = if idx > 0 {
                    format!("\n==> {raw} <==\n")
                } else {
                    format!("==> {raw} <==\n")
                };
                if let Err(e) = sink.write_str(&hdr) {
                    return handle_builtin_sink_err(cmd_name, e, err_out, local_sink);
                }
            }
            let content = String::from_utf8_lossy(slice);
            if let Err(e) = sink.write_str(&content) {
                return handle_builtin_sink_err(cmd_name, e, err_out, local_sink);
            }
            continue;
        }

        let path = match sandbox.resolve_path(cwd, raw) {
            Ok(p) => p,
            Err(err) => {
                err_out.push_str(&format!("{cmd_name}: {err}\n"));
                code = 1;
                continue;
            }
        };
        if path.is_dir() {
            err_out.push_str(&format!("{cmd_name}: {raw}: Is a directory\n"));
            code = 1;
            continue;
        }

        if is_tail {
            let bytes = match read_file_tail_bytes(&path, limit) {
                Ok(b) => b,
                Err(err) => {
                    err_out.push_str(&format!("{cmd_name}: {raw}: {err}\n"));
                    code = 1;
                    continue;
                }
            };
            if multi {
                let hdr = if idx > 0 {
                    format!("\n==> {raw} <==\n")
                } else {
                    format!("==> {raw} <==\n")
                };
                if let Err(e) = sink.write_str(&hdr) {
                    return handle_builtin_sink_err(cmd_name, e, err_out, local_sink);
                }
            }
            let content = String::from_utf8_lossy(&bytes);
            if let Err(e) = sink.write_str(&content) {
                return handle_builtin_sink_err(cmd_name, e, err_out, local_sink);
            }
        } else {
            let file = match fs::File::open(&path) {
                Ok(f) => f,
                Err(err) => {
                    err_out.push_str(&format!("{cmd_name}: {raw}: {err}\n"));
                    code = 1;
                    continue;
                }
            };
            if multi {
                let hdr = if idx > 0 {
                    format!("\n==> {raw} <==\n")
                } else {
                    format!("==> {raw} <==\n")
                };
                if let Err(e) = sink.write_str(&hdr) {
                    return handle_builtin_sink_err(cmd_name, e, err_out, local_sink);
                }
            }
            let mut limited = file.take(limit);
            if let Err(err) = stream_reader_utf8_chunks(&mut limited, sink, interrupt_flag) {
                match err {
                    Ok(se) => return handle_builtin_sink_err(cmd_name, se, err_out, local_sink),
                    Err(io_e) => {
                        err_out.push_str(&format!("{cmd_name}: {raw}: {io_e}\n"));
                        code = 1;
                    }
                }
            }
        }
    }

    finish_sink_cmd(cmd_name, code, err_out, local_sink)
}

fn cmd_head(
    args: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
    stdout_sink: Option<&mut dyn OutputSink>,
) -> (i32, String, String) {
    let (mode, files) = match parse_head_tail_args(args, "head") {
        Ok(v) => v,
        Err(err) => return (1, String::new(), err),
    };
    let count = match mode {
        HeadTailMode::Bytes(n) => {
            return cmd_head_or_tail_bytes(
                &files,
                n,
                stdin,
                cwd,
                sandbox,
                "head",
                false,
                interrupt_flag,
                stdout_sink,
            )
        }
        HeadTailMode::Lines(n) => n,
    };

    let targets: Vec<String> = if files.is_empty() {
        vec!["-".to_string()]
    } else {
        files
    };
    let multi = targets.len() > 1;
    let mut local_sink = if stdout_sink.is_none() {
        Some(BoundedStringSink::bytes_bounded(MAX_OUTPUT_BYTES))
    } else {
        None
    };
    let sink: &mut dyn OutputSink = match stdout_sink {
        Some(s) => s,
        None => local_sink.as_mut().unwrap(),
    };

    let mut err_out = String::new();
    let mut code = 0;
    let mut line_buf = Vec::with_capacity(4096);

    for (idx, raw) in targets.iter().enumerate() {
        if interrupt_flag.load(Ordering::SeqCst) {
            return handle_builtin_sink_err("head", SinkError::Interrupted, err_out, local_sink);
        }
        if sink.is_broken() {
            return handle_builtin_sink_err("head", SinkError::BrokenPipe, err_out, local_sink);
        }

        if raw == "-" {
            if multi {
                let hdr = if idx > 0 {
                    format!("\n==> {raw} <==\n")
                } else {
                    format!("==> {raw} <==\n")
                };
                if let Err(e) = sink.write_str(&hdr) {
                    return handle_builtin_sink_err("head", e, err_out, local_sink);
                }
            }
            for line in stdin.split_inclusive('\n').take(count) {
                if let Err(e) = sink.write_str(line) {
                    return handle_builtin_sink_err("head", e, err_out, local_sink);
                }
            }
            continue;
        }

        let path = match sandbox.resolve_path(cwd, raw) {
            Ok(p) => p,
            Err(err) => {
                err_out.push_str(&format!("head: {err}\n"));
                code = 1;
                continue;
            }
        };
        if path.is_dir() {
            err_out.push_str(&format!("head: {raw}: Is a directory\n"));
            code = 1;
            continue;
        }
        let file = match fs::File::open(&path) {
            Ok(f) => f,
            Err(err) => {
                err_out.push_str(&format!("head: {raw}: {err}\n"));
                code = 1;
                continue;
            }
        };
        if multi {
            let hdr = if idx > 0 {
                format!("\n==> {raw} <==\n")
            } else {
                format!("==> {raw} <==\n")
            };
            if let Err(e) = sink.write_str(&hdr) {
                return handle_builtin_sink_err("head", e, err_out, local_sink);
            }
        }
        if count == 0 {
            continue;
        }
        let mut reader = BufReader::with_capacity(64 * 1024, file);
        let mut emitted = 0usize;
        while emitted < count {
            if interrupt_flag.load(Ordering::SeqCst) {
                return handle_builtin_sink_err("head", SinkError::Interrupted, err_out, local_sink);
            }
            match read_bounded_line(&mut reader, &mut line_buf, MAX_OUTPUT_BYTES) {
                Ok(status) => {
                    if status.eof {
                        break;
                    }
                    let s = String::from_utf8_lossy(&line_buf);
                    let res = if status.had_newline {
                        sink.write_line(&s)
                    } else {
                        sink.write_str(&s)
                    };
                    if let Err(e) = res {
                        return handle_builtin_sink_err("head", e, err_out, local_sink);
                    }
                    emitted += 1;
                }
                Err(io_e) => {
                    err_out.push_str(&format!("head: {raw}: {io_e}\n"));
                    code = 1;
                    break;
                }
            }
        }
    }

    finish_sink_cmd("head", code, err_out, local_sink)
}

fn cmd_tail(
    args: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
    stdout_sink: Option<&mut dyn OutputSink>,
) -> (i32, String, String) {
    let (mode, files) = match parse_head_tail_args(args, "tail") {
        Ok(v) => v,
        Err(err) => return (1, String::new(), err),
    };
    let count = match mode {
        HeadTailMode::Bytes(n) => {
            return cmd_head_or_tail_bytes(
                &files,
                n,
                stdin,
                cwd,
                sandbox,
                "tail",
                true,
                interrupt_flag,
                stdout_sink,
            )
        }
        HeadTailMode::Lines(n) => n,
    };

    let targets: Vec<String> = if files.is_empty() {
        vec!["-".to_string()]
    } else {
        files
    };
    let multi = targets.len() > 1;
    let mut local_sink = if stdout_sink.is_none() {
        Some(BoundedStringSink::bytes_bounded(MAX_OUTPUT_BYTES))
    } else {
        None
    };
    let sink: &mut dyn OutputSink = match stdout_sink {
        Some(s) => s,
        None => local_sink.as_mut().unwrap(),
    };

    let mut err_out = String::new();
    let mut code = 0;
    let mut line_buf = Vec::with_capacity(4096);

    for (idx, raw) in targets.iter().enumerate() {
        if interrupt_flag.load(Ordering::SeqCst) {
            return handle_builtin_sink_err("tail", SinkError::Interrupted, err_out, local_sink);
        }
        if sink.is_broken() {
            return handle_builtin_sink_err("tail", SinkError::BrokenPipe, err_out, local_sink);
        }

        if raw == "-" {
            if multi {
                let hdr = if idx > 0 {
                    format!("\n==> {raw} <==\n")
                } else {
                    format!("==> {raw} <==\n")
                };
                if let Err(e) = sink.write_str(&hdr) {
                    return handle_builtin_sink_err("tail", e, err_out, local_sink);
                }
            }
            let mut tail_ring = TailLinesSink::new(count);
            for line in stdin.split_inclusive('\n') {
                let _ = tail_ring.write_str(line);
            }
            if let Err(e) = sink.write_str(&tail_ring.finish()) {
                return handle_builtin_sink_err("tail", e, err_out, local_sink);
            }
            continue;
        }

        let path = match sandbox.resolve_path(cwd, raw) {
            Ok(p) => p,
            Err(err) => {
                err_out.push_str(&format!("tail: {err}\n"));
                code = 1;
                continue;
            }
        };
        if path.is_dir() {
            err_out.push_str(&format!("tail: {raw}: Is a directory\n"));
            code = 1;
            continue;
        }
        let file = match fs::File::open(&path) {
            Ok(f) => f,
            Err(err) => {
                err_out.push_str(&format!("tail: {raw}: {err}\n"));
                code = 1;
                continue;
            }
        };
        if multi {
            let hdr = if idx > 0 {
                format!("\n==> {raw} <==\n")
            } else {
                format!("==> {raw} <==\n")
            };
            if let Err(e) = sink.write_str(&hdr) {
                return handle_builtin_sink_err("tail", e, err_out, local_sink);
            }
        }
        let mut reader = BufReader::with_capacity(64 * 1024, file);
        let mut tail_ring = TailLinesSink::new(count);
        let mut read_failed = false;
        loop {
            if interrupt_flag.load(Ordering::SeqCst) {
                return handle_builtin_sink_err("tail", SinkError::Interrupted, err_out, local_sink);
            }
            match read_bounded_line(&mut reader, &mut line_buf, MAX_OUTPUT_BYTES) {
                Ok(status) => {
                    if status.eof {
                        break;
                    }
                    let s = String::from_utf8_lossy(&line_buf);
                    if status.had_newline {
                        let _ = tail_ring.write_line(&s);
                    } else {
                        let _ = tail_ring.write_str(&s);
                    }
                }
                Err(io_e) => {
                    err_out.push_str(&format!("tail: {raw}: {io_e}\n"));
                    code = 1;
                    read_failed = true;
                    break;
                }
            }
        }
        if !read_failed {
            if let Err(e) = sink.write_str(&tail_ring.finish()) {
                return handle_builtin_sink_err("tail", e, err_out, local_sink);
            }
        }
    }

    finish_sink_cmd("tail", code, err_out, local_sink)
}

fn copy_dir_recursive(
    src: &Path,
    dst: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
) -> Result<(), String> {
    if interrupt_flag.load(Ordering::SeqCst) {
        return Err("Interrupted".to_string());
    }
    if !src.starts_with(&sandbox.root)
        || !dst.starts_with(&sandbox.root)
        || sandbox.is_protected_db_path(src)
        || sandbox.is_protected_db_path(dst)
    {
        return Err("Access denied: path outside VibeArbor sandbox".to_string());
    }
    if sandbox.is_protected_git_hooks_path(dst) {
        return Err("Access denied: writing to .git/hooks is prohibited".to_string());
    }
    if sandbox.is_protected_git_path(dst) {
        return Err(
            "Access denied: direct writes to .git are prohibited (use git subcommands)".to_string(),
        );
    }
    fs::create_dir_all(dst).map_err(|e| format!("{}: {e}", dst.display()))?;
    let entries = fs::read_dir(src).map_err(|e| format!("{}: {e}", src.display()))?;
    for entry in entries.filter_map(Result::ok) {
        let Ok(ft) = entry.file_type() else {
            continue;
        };
        if ft.is_symlink() {
            continue;
        }
        let src_child = entry.path();
        if !src_child.starts_with(&sandbox.root) || sandbox.is_protected_db_path(&src_child) {
            continue;
        }
        let dst_child = dst.join(entry.file_name());
        if ft.is_dir() {
            copy_dir_recursive(&src_child, &dst_child, sandbox, interrupt_flag)?;
        } else if ft.is_file() {
            if sandbox.is_protected_git_path(&dst_child) {
                return Err(
                    "Access denied: direct writes to .git are prohibited (use git subcommands)"
                        .to_string(),
                );
            }
            fs::copy(&src_child, &dst_child)
                .map_err(|e| format!("{}: {e}", src_child.display()))?;
        }
    }
    Ok(())
}

fn cmd_cp(
    args: &[String],
    cwd: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
) -> (i32, String, String) {
    let mut recursive = false;
    let mut positional = Vec::new();
    let mut end_of_opts = false;

    for arg in args {
        if !end_of_opts && arg == "--" {
            end_of_opts = true;
            continue;
        }
        if !end_of_opts && arg.starts_with('-') && arg.len() > 1 {
            for ch in arg[1..].chars() {
                match ch {
                    'r' | 'R' => recursive = true,
                    'f' => {}
                    _ => return (1, String::new(), format!("cp: invalid option -- '{ch}'\n")),
                }
            }
            continue;
        }
        positional.push(arg.clone());
    }

    if positional.len() < 2 {
        return (1, String::new(), "cp: missing file operand\n".to_string());
    }

    let dst_raw = positional.pop().unwrap();
    let dst_path = match sandbox.resolve_write_path(cwd, &dst_raw) {
        Ok(p) => p,
        Err(err) => return (1, String::new(), format!("cp: {err}\n")),
    };
    let dst_is_dir = dst_path.is_dir();

    if positional.len() > 1 && !dst_is_dir {
        return (
            1,
            String::new(),
            format!("cp: target '{dst_raw}' is not a directory\n"),
        );
    }

    let mut err_out = String::new();
    let mut code = 0;

    for src_raw in &positional {
        let src_path = match sandbox.resolve_path(cwd, src_raw) {
            Ok(p) => p,
            Err(err) => {
                err_out.push_str(&format!("cp: {err}\n"));
                code = 1;
                continue;
            }
        };
        if !src_path.exists() {
            err_out.push_str(&format!("cp: {src_raw}: No such file or directory\n"));
            code = 1;
            continue;
        }
        let target = if dst_is_dir {
            match src_path.file_name() {
                Some(name) => dst_path.join(name),
                None => dst_path.clone(),
            }
        } else {
            dst_path.clone()
        };
        if !target.starts_with(&sandbox.root) || sandbox.is_protected_db_path(&target) {
            err_out.push_str("cp: Access denied: path outside VibeArbor sandbox\n");
            code = 1;
            continue;
        }
        if sandbox.is_protected_git_hooks_path(&target) {
            err_out.push_str("cp: Access denied: writing to .git/hooks is prohibited\n");
            code = 1;
            continue;
        }
        if sandbox.is_protected_git_path(&target) {
            err_out.push_str(
                "cp: Access denied: direct writes to .git are prohibited (use git subcommands)\n",
            );
            code = 1;
            continue;
        }

        if src_path.is_dir() {
            if !recursive {
                err_out.push_str(&format!(
                    "cp: -r not specified; omitting directory '{src_raw}'\n"
                ));
                code = 1;
                continue;
            }
            if let Err(msg) = copy_dir_recursive(&src_path, &target, sandbox, interrupt_flag) {
                err_out.push_str(&format!("cp: {msg}\n"));
                code = 1;
            }
        } else if let Err(err) = fs::copy(&src_path, &target) {
            err_out.push_str(&format!("cp: {src_raw}: {err}\n"));
            code = 1;
        }
    }

    (code, String::new(), err_out)
}

fn dir_contains_protected_git_path(path: &Path, sandbox: &SandboxPolicy) -> bool {
    if sandbox.is_protected_git_path(path) {
        return true;
    }
    let Ok(meta) = fs::symlink_metadata(path) else {
        return false;
    };
    if !meta.is_dir() {
        return false;
    }
    let mut stack = vec![path.to_path_buf()];
    while let Some(dir) = stack.pop() {
        if sandbox.is_protected_git_path(&dir) {
            return true;
        }
        let Ok(entries) = fs::read_dir(&dir) else {
            continue;
        };
        for entry in entries.filter_map(Result::ok) {
            let name = entry.file_name();
            if name.to_string_lossy().eq_ignore_ascii_case(".git") {
                return true;
            }
            let Ok(ft) = entry.file_type() else {
                continue;
            };
            if !ft.is_symlink() && ft.is_dir() {
                stack.push(entry.path());
            }
        }
    }
    false
}

fn dir_contains_protected_git_hooks(path: &Path, sandbox: &SandboxPolicy) -> bool {
    if sandbox.is_protected_git_hooks_path(path) {
        return true;
    }
    let Ok(meta) = fs::symlink_metadata(path) else {
        return false;
    };
    if !meta.is_dir() {
        return false;
    }
    let mut stack = vec![path.to_path_buf()];
    while let Some(dir) = stack.pop() {
        if sandbox.is_protected_git_hooks_path(&dir) {
            return true;
        }
        let dir_is_git = dir
            .file_name()
            .is_some_and(|n| n.to_string_lossy().eq_ignore_ascii_case(".git"));
        let Ok(entries) = fs::read_dir(&dir) else {
            continue;
        };
        for entry in entries.filter_map(Result::ok) {
            let name = entry.file_name();
            if dir_is_git && name.to_string_lossy().eq_ignore_ascii_case("hooks") {
                return true;
            }
            let Ok(ft) = entry.file_type() else {
                continue;
            };
            if !ft.is_symlink() && ft.is_dir() {
                stack.push(entry.path());
            }
        }
    }
    false
}

fn cmd_mv(args: &[String], cwd: &Path, sandbox: &SandboxPolicy) -> (i32, String, String) {
    let mut positional = Vec::new();
    let mut end_of_opts = false;

    for arg in args {
        if !end_of_opts && arg == "--" {
            end_of_opts = true;
            continue;
        }
        if !end_of_opts && arg.starts_with('-') && arg.len() > 1 {
            for ch in arg[1..].chars() {
                if !matches!(ch, 'f' | 'n') {
                    return (1, String::new(), format!("mv: invalid option -- '{ch}'\n"));
                }
            }
            continue;
        }
        positional.push(arg.clone());
    }

    if positional.len() < 2 {
        return (1, String::new(), "mv: missing file operand\n".to_string());
    }

    let dst_raw = positional.pop().unwrap();
    let dst_path = match sandbox.resolve_write_path(cwd, &dst_raw) {
        Ok(p) => p,
        Err(err) => return (1, String::new(), format!("mv: {err}\n")),
    };
    let dst_is_dir = dst_path.is_dir();

    if positional.len() > 1 && !dst_is_dir {
        return (
            1,
            String::new(),
            format!("mv: target '{dst_raw}' is not a directory\n"),
        );
    }

    let mut err_out = String::new();
    let mut code = 0;

    for src_raw in &positional {
        let src_path = match sandbox.resolve_write_path(cwd, src_raw) {
            Ok(p) => p,
            Err(err) => {
                err_out.push_str(&format!("mv: {err}\n"));
                code = 1;
                continue;
            }
        };
        if !src_path.exists() {
            err_out.push_str(&format!("mv: {src_raw}: No such file or directory\n"));
            code = 1;
            continue;
        }
        let target = if dst_is_dir {
            match src_path.file_name() {
                Some(name) => dst_path.join(name),
                None => dst_path.clone(),
            }
        } else {
            dst_path.clone()
        };
        if !target.starts_with(&sandbox.root) || sandbox.is_protected_db_path(&target) {
            err_out.push_str("mv: Access denied: path outside VibeArbor sandbox\n");
            code = 1;
            continue;
        }
        if sandbox.is_protected_git_hooks_path(&target)
            || dir_contains_protected_git_hooks(&src_path, sandbox)
        {
            err_out.push_str("mv: Access denied: writing to .git/hooks is prohibited\n");
            code = 1;
            continue;
        }
        if sandbox.is_protected_git_path(&target)
            || dir_contains_protected_git_path(&src_path, sandbox)
            || target
                .file_name()
                .is_some_and(|n| n.to_string_lossy().eq_ignore_ascii_case(".git"))
        {
            err_out.push_str(
                "mv: Access denied: direct writes to .git are prohibited (use git subcommands)\n",
            );
            code = 1;
            continue;
        }
        if let Err(err) = fs::rename(&src_path, &target) {
            err_out.push_str(&format!("mv: {src_raw}: {err}\n"));
            code = 1;
        }
    }

    (code, String::new(), err_out)
}

fn cmd_rm(
    args: &[String],
    cwd: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
) -> (i32, String, String) {
    let mut recursive = false;
    let mut force = false;
    let mut targets = Vec::new();
    let mut end_of_opts = false;

    for arg in args {
        if !end_of_opts && arg == "--" {
            end_of_opts = true;
            continue;
        }
        if !end_of_opts && arg.starts_with('-') && arg.len() > 1 {
            for ch in arg[1..].chars() {
                match ch {
                    'r' | 'R' => recursive = true,
                    'f' => force = true,
                    _ => return (1, String::new(), format!("rm: invalid option -- '{ch}'\n")),
                }
            }
            continue;
        }
        targets.push(arg.clone());
    }

    if targets.is_empty() {
        if force {
            return (0, String::new(), String::new());
        }
        return (1, String::new(), "rm: missing operand\n".to_string());
    }

    let mut err_out = String::new();
    let mut code = 0;

    for raw in targets {
        if interrupt_flag.load(Ordering::SeqCst) {
            return (130, String::new(), "Interrupted\n".to_string());
        }
        let path = match sandbox.resolve_write_path(cwd, &raw) {
            Ok(p) => p,
            Err(err) => {
                err_out.push_str(&format!("rm: {err}\n"));
                code = 1;
                continue;
            }
        };
        if path == sandbox.root {
            err_out.push_str("rm: Access denied: cannot remove sandbox root\n");
            code = 1;
            continue;
        }
        let Ok(meta) = fs::symlink_metadata(&path) else {
            if !force {
                err_out.push_str(&format!("rm: {raw}: No such file or directory\n"));
                code = 1;
            }
            continue;
        };

        if meta.is_dir() {
            if !recursive {
                err_out.push_str(&format!("rm: {raw}: is a directory\n"));
                code = 1;
                continue;
            }
            if dir_contains_protected_git_hooks(&path, sandbox) {
                err_out.push_str("rm: Access denied: writing to .git/hooks is prohibited\n");
                code = 1;
                continue;
            }
            if dir_contains_protected_git_path(&path, sandbox) {
                err_out.push_str(
                    "rm: Access denied: direct writes to .git are prohibited (use git subcommands)\n",
                );
                code = 1;
                continue;
            }
            if let Err(err) = fs::remove_dir_all(&path) {
                err_out.push_str(&format!("rm: {raw}: {err}\n"));
                code = 1;
            }
        } else if let Err(err) = fs::remove_file(&path) {
            if !force {
                err_out.push_str(&format!("rm: {raw}: {err}\n"));
                code = 1;
            }
        }
    }

    (code, String::new(), err_out)
}

fn cmd_mkdir(args: &[String], cwd: &Path, sandbox: &SandboxPolicy) -> (i32, String, String) {
    let mut parents = false;
    let mut targets = Vec::new();
    let mut end_of_opts = false;

    for arg in args {
        if !end_of_opts && arg == "--" {
            end_of_opts = true;
            continue;
        }
        if !end_of_opts && arg == "-p" {
            parents = true;
            continue;
        }
        if !end_of_opts && arg.starts_with('-') && arg.len() > 1 {
            return (1, String::new(), format!("mkdir: invalid option '{arg}'\n"));
        }
        targets.push(arg.clone());
    }

    if targets.is_empty() {
        return (1, String::new(), "mkdir: missing operand\n".to_string());
    }

    let mut err_out = String::new();
    let mut code = 0;

    for raw in targets {
        let path = match sandbox.resolve_write_path(cwd, &raw) {
            Ok(p) => p,
            Err(err) => {
                err_out.push_str(&format!("mkdir: {err}\n"));
                code = 1;
                continue;
            }
        };
        let res = if parents {
            fs::create_dir_all(&path)
        } else {
            fs::create_dir(&path)
        };
        if let Err(err) = res {
            err_out.push_str(&format!("mkdir: {raw}: {err}\n"));
            code = 1;
        }
    }

    (code, String::new(), err_out)
}

fn cmd_touch(args: &[String], cwd: &Path, sandbox: &SandboxPolicy) -> (i32, String, String) {
    if args.is_empty() {
        return (
            1,
            String::new(),
            "touch: missing file operand\n".to_string(),
        );
    }

    let mut err_out = String::new();
    let mut code = 0;

    for raw in args {
        let path = match sandbox.resolve_write_path(cwd, raw) {
            Ok(p) => p,
            Err(err) => {
                err_out.push_str(&format!("touch: {err}\n"));
                code = 1;
                continue;
            }
        };
        match OpenOptions::new().create(true).append(true).open(&path) {
            Ok(mut f) => {
                let _ = f.flush();
            }
            Err(err) => {
                err_out.push_str(&format!("touch: {raw}: {err}\n"));
                code = 1;
            }
        }
    }

    (code, String::new(), err_out)
}

fn cmd_echo(args: &[String]) -> (i32, String, String) {
    let mut trailing_newline = true;
    let mut interpret_escapes = false;
    let mut idx = 0;

    while idx < args.len() {
        let arg = &args[idx];
        if arg.starts_with('-')
            && arg.len() > 1
            && arg[1..].chars().all(|c| matches!(c, 'n' | 'e' | 'E'))
        {
            for ch in arg[1..].chars() {
                match ch {
                    'n' => trailing_newline = false,
                    'e' => interpret_escapes = true,
                    'E' => interpret_escapes = false,
                    _ => {}
                }
            }
            idx += 1;
        } else {
            break;
        }
    }

    let joined = args[idx..].join(" ");
    let mut out = if interpret_escapes {
        unescape_c_escapes(&joined)
    } else {
        joined
    };
    if trailing_newline {
        out.push('\n');
    }
    (0, out, String::new())
}

fn unescape_c_escapes(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut chars = s.chars();
    while let Some(ch) = chars.next() {
        if ch != '\\' {
            out.push(ch);
            continue;
        }
        match chars.next() {
            Some('n') => out.push('\n'),
            Some('t') => out.push('\t'),
            Some('r') => out.push('\r'),
            Some('\\') => out.push('\\'),
            Some('0') => out.push('\0'),
            Some(other) => {
                out.push('\\');
                out.push(other);
            }
            None => out.push('\\'),
        }
    }
    out
}

const MAX_PRINTF_WIDTH: usize = 65_536;
const MAX_SEQ_COUNT: usize = 100_000;

struct PrintfFlags {
    left_align: bool,
    plus: bool,
    space: bool,
    alt: bool,
    zero_pad: bool,
}

fn parse_printf_escape(chars: &[char], idx: usize) -> (Option<char>, usize, bool) {
    if idx >= chars.len() {
        return (Some('\\'), idx, false);
    }
    match chars[idx] {
        'a' => (Some('\x07'), idx + 1, false),
        'b' => (Some('\x08'), idx + 1, false),
        'c' => (None, idx + 1, true),
        'f' => (Some('\x0c'), idx + 1, false),
        'n' => (Some('\n'), idx + 1, false),
        'r' => (Some('\r'), idx + 1, false),
        't' => (Some('\t'), idx + 1, false),
        'v' => (Some('\x0b'), idx + 1, false),
        '\\' => (Some('\\'), idx + 1, false),
        'x' => {
            let mut j = idx + 1;
            let mut val = 0u32;
            let mut count = 0;
            while count < 2 && j < chars.len() {
                if let Some(d) = chars[j].to_digit(16) {
                    val = (val << 4) | d;
                    j += 1;
                    count += 1;
                } else {
                    break;
                }
            }
            if count == 0 {
                (Some('x'), idx + 1, false)
            } else {
                (Some(char::from((val & 0xFF) as u8)), j, false)
            }
        }
        'u' => {
            let mut j = idx + 1;
            let mut val = 0u32;
            let mut count = 0;
            while count < 4 && j < chars.len() {
                if let Some(d) = chars[j].to_digit(16) {
                    val = (val << 4) | d;
                    j += 1;
                    count += 1;
                } else {
                    break;
                }
            }
            if count == 0 {
                (Some('u'), idx + 1, false)
            } else {
                let c = char::from_u32(val).unwrap_or('\u{FFFD}');
                (Some(c), j, false)
            }
        }
        '0' => {
            let mut j = idx + 1;
            let mut val = 0u32;
            let mut count = 0;
            while count < 3 && j < chars.len() && ('0'..='7').contains(&chars[j]) {
                val = (val << 3) | (chars[j] as u32 - '0' as u32);
                j += 1;
                count += 1;
            }
            (Some(char::from((val & 0xFF) as u8)), j, false)
        }
        c if ('1'..='7').contains(&c) => {
            let mut j = idx;
            let mut val = 0u32;
            let mut count = 0;
            while count < 3 && j < chars.len() && ('0'..='7').contains(&chars[j]) {
                val = (val << 3) | (chars[j] as u32 - '0' as u32);
                j += 1;
                count += 1;
            }
            (Some(char::from((val & 0xFF) as u8)), j, false)
        }
        other => (Some(other), idx + 1, false),
    }
}

fn unescape_printf_b(s: &str) -> (String, bool) {
    let chars: Vec<char> = s.chars().collect();
    let mut out = String::with_capacity(s.len());
    let mut i = 0;
    while i < chars.len() {
        if chars[i] != '\\' {
            out.push(chars[i]);
            i += 1;
            continue;
        }
        let (ch_opt, next_i, stop) = parse_printf_escape(&chars, i + 1);
        if stop {
            return (out, true);
        }
        if let Some(c) = ch_opt {
            if next_i == i + 2
                && !matches!(
                    chars.get(i + 1),
                    Some('a' | 'b' | 'f' | 'n' | 'r' | 't' | 'v' | '\\' | '0')
                )
            {
                out.push('\\');
            }
            out.push(c);
        }
        i = next_i;
    }
    (out, false)
}

fn parse_printf_i64(raw: &str) -> Result<i64, String> {
    let s = raw.trim();
    if s.is_empty() {
        return Ok(0);
    }
    if (s.starts_with('\'') || s.starts_with('"')) && s.chars().count() >= 2 {
        let ch = s.chars().nth(1).unwrap_or('\0');
        return Ok(i64::from(ch as u32));
    }
    let (neg, rest) = if let Some(r) = s.strip_prefix('-') {
        (true, r)
    } else if let Some(r) = s.strip_prefix('+') {
        (false, r)
    } else {
        (false, s)
    };
    let mag: u64 = if let Some(hex) = rest.strip_prefix("0x").or_else(|| rest.strip_prefix("0X")) {
        if hex.is_empty() {
            return Err(format!("printf: '{raw}': invalid number\n"));
        }
        u64::from_str_radix(hex, 16)
            .map_err(|_| format!("printf: '{raw}': invalid number\n"))?
    } else if rest.starts_with('0') && rest.len() > 1 {
        u64::from_str_radix(rest, 8)
            .map_err(|_| format!("printf: '{raw}': invalid number\n"))?
    } else {
        rest.parse::<u64>()
            .map_err(|_| format!("printf: '{raw}': invalid number\n"))?
    };
    if neg {
        Ok((mag as i64).wrapping_neg())
    } else {
        Ok(mag as i64)
    }
}

fn parse_printf_u64(raw: &str) -> Result<u64, String> {
    parse_printf_i64(raw).map(|v| v as u64)
}

fn format_printf_int(
    prefix: &str,
    digits: String,
    width: usize,
    prec: Option<usize>,
    flags: &PrintfFlags,
) -> String {
    let mut d = digits;
    if let Some(p) = prec {
        if d.len() < p {
            d = format!("{}{}", "0".repeat(p - d.len()), d);
        }
    }
    let total_len = prefix.len() + d.len();
    if width <= total_len {
        return format!("{prefix}{d}");
    }
    let pad_len = width - total_len;
    if flags.left_align {
        format!("{prefix}{d}{}", " ".repeat(pad_len))
    } else if flags.zero_pad && prec.is_none() {
        format!("{prefix}{}{d}", "0".repeat(pad_len))
    } else {
        format!("{}{prefix}{d}", " ".repeat(pad_len))
    }
}

fn format_sci(abs_val: f64, prec: usize, alt: bool) -> String {
    let (mut exp, mut mant) = if abs_val == 0.0 {
        (0i32, 0.0f64)
    } else {
        let e = abs_val.log10().floor() as i32;
        (e, abs_val / 10f64.powi(e))
    };
    let mut mant_str = format!("{mant:.prec$}");
    if abs_val != 0.0 && mant_str.starts_with("10") {
        exp += 1;
        mant /= 10.0;
        mant_str = format!("{mant:.prec$}");
    }
    if alt && prec == 0 && !mant_str.contains('.') {
        mant_str.push('.');
    }
    format!("{mant_str}e{exp:+03}")
}

fn format_printf_float(
    val: f64,
    spec: char,
    width: usize,
    prec: Option<usize>,
    flags: &PrintfFlags,
) -> String {
    let neg = val.is_sign_negative() && !val.is_nan();
    let sign_prefix = if neg {
        "-"
    } else if flags.plus {
        "+"
    } else if flags.space {
        " "
    } else {
        ""
    };

    if val.is_nan() {
        return format_printf_pad("", "nan".to_string(), width, flags.left_align, false);
    }
    if val.is_infinite() {
        return format_printf_pad(
            sign_prefix,
            "inf".to_string(),
            width,
            flags.left_align,
            false,
        );
    }

    let abs_val = val.abs();
    let body = match spec {
        'f' => {
            let p = prec.unwrap_or(6);
            let mut s = format!("{abs_val:.p$}");
            if flags.alt && p == 0 && !s.contains('.') {
                s.push('.');
            }
            s
        }
        'e' => {
            let p = prec.unwrap_or(6);
            format_sci(abs_val, p, flags.alt)
        }
        'g' => {
            let sig = prec.unwrap_or(6).max(1);
            let exp = if abs_val == 0.0 {
                0
            } else {
                abs_val.log10().floor() as i32
            };
            if exp < -4 || exp >= sig as i32 {
                let mut s = format_sci(abs_val, sig - 1, flags.alt);
                if !flags.alt {
                    if let Some((mant, exp_part)) = s.split_once('e') {
                        let trimmed = if mant.contains('.') {
                            mant.trim_end_matches('0').trim_end_matches('.')
                        } else {
                            mant
                        };
                        s = format!("{trimmed}e{exp_part}");
                    }
                }
                s
            } else {
                let dec_p = (sig as i32 - 1 - exp).max(0) as usize;
                let mut s = format!("{abs_val:.dec_p$}");
                if !flags.alt && s.contains('.') {
                    s = s.trim_end_matches('0').trim_end_matches('.').to_string();
                } else if flags.alt && dec_p == 0 && !s.contains('.') {
                    s.push('.');
                }
                s
            }
        }
        _ => unreachable!(),
    };

    format_printf_pad(
        sign_prefix,
        body,
        width,
        flags.left_align,
        flags.zero_pad,
    )
}

fn format_printf_pad(
    prefix: &str,
    body: String,
    width: usize,
    left_align: bool,
    zero_pad: bool,
) -> String {
    let total = prefix.len() + body.len();
    if width <= total {
        return format!("{prefix}{body}");
    }
    let pad = width - total;
    if left_align {
        format!("{prefix}{body}{}", " ".repeat(pad))
    } else if zero_pad {
        format!("{prefix}{}{body}", "0".repeat(pad))
    } else {
        format!("{}{prefix}{body}", " ".repeat(pad))
    }
}

fn format_printf_str(s: &str, width: usize, prec: Option<usize>, left_align: bool) -> String {
    let truncated: String = match prec {
        Some(p) => s.chars().take(p).collect(),
        None => s.to_string(),
    };
    let char_len = truncated.chars().count();
    if width <= char_len {
        return truncated;
    }
    let pad = " ".repeat(width - char_len);
    if left_align {
        format!("{truncated}{pad}")
    } else {
        format!("{pad}{truncated}")
    }
}

fn cmd_printf(args: &[String]) -> (i32, String, String) {
    let args = if args.first().map(String::as_str) == Some("--") {
        &args[1..]
    } else {
        args
    };
    let Some(fmt_raw) = args.first() else {
        return (
            1,
            String::new(),
            "printf: missing format string\n".to_string(),
        );
    };
    let rest = &args[1..];
    let mut out = String::new();
    let mut err_out = String::new();
    let mut exit_code = 0;
    let mut arg_idx = 0usize;
    let chars: Vec<char> = fmt_raw.chars().collect();

    loop {
        let start_arg_idx = arg_idx;
        let mut i = 0;
        while i < chars.len() {
            let ch = chars[i];
            if ch == '\\' {
                let (ch_opt, next_i, stop) = parse_printf_escape(&chars, i + 1);
                if stop {
                    return (exit_code, out, err_out);
                }
                if let Some(c) = ch_opt {
                    if next_i == i + 2
                        && !matches!(
                            chars.get(i + 1),
                            Some(
                                'a' | 'b'
                                    | 'f'
                                    | 'n'
                                    | 'r'
                                    | 't'
                                    | 'v'
                                    | '\\'
                                    | '0'
                            )
                        )
                    {
                        out.push('\\');
                    }
                    out.push(c);
                }
                i = next_i;
                continue;
            }

            if ch == '%' {
                i += 1;
                if i < chars.len() && chars[i] == '%' {
                    out.push('%');
                    i += 1;
                    continue;
                }

                let mut flags = PrintfFlags {
                    left_align: false,
                    plus: false,
                    space: false,
                    alt: false,
                    zero_pad: false,
                };
                while i < chars.len() {
                    match chars[i] {
                        '-' => flags.left_align = true,
                        '+' => flags.plus = true,
                        ' ' => flags.space = true,
                        '#' => flags.alt = true,
                        '0' => flags.zero_pad = true,
                        _ => break,
                    }
                    i += 1;
                }
                if flags.left_align {
                    flags.zero_pad = false;
                }
                if flags.plus {
                    flags.space = false;
                }

                let width: usize = if i < chars.len() && chars[i] == '*' {
                    i += 1;
                    let w_arg = rest.get(arg_idx).map(String::as_str).unwrap_or("0");
                    arg_idx += 1;
                    let w = match parse_printf_i64(w_arg) {
                        Ok(v) => v,
                        Err(e) => {
                            err_out.push_str(&e);
                            exit_code = 1;
                            0
                        }
                    };
                    let abs_w = if w < 0 {
                        flags.left_align = true;
                        flags.zero_pad = false;
                        w.unsigned_abs()
                    } else {
                        w as u64
                    };
                    if abs_w > MAX_PRINTF_WIDTH as u64 {
                        return (
                            1,
                            String::new(),
                            format!("printf: width exceeds maximum ({MAX_PRINTF_WIDTH})\n"),
                        );
                    }
                    abs_w as usize
                } else {
                    let mut w = 0usize;
                    while i < chars.len() && chars[i].is_ascii_digit() {
                        let d = chars[i] as usize - '0' as usize;
                        w = w.saturating_mul(10).saturating_add(d);
                        if w > MAX_PRINTF_WIDTH {
                            return (
                                1,
                                String::new(),
                                format!("printf: width exceeds maximum ({MAX_PRINTF_WIDTH})\n"),
                            );
                        }
                        i += 1;
                    }
                    w
                };

                let prec: Option<usize> = if i < chars.len() && chars[i] == '.' {
                    i += 1;
                    if i < chars.len() && chars[i] == '*' {
                        i += 1;
                        let p_arg = rest.get(arg_idx).map(String::as_str).unwrap_or("0");
                        arg_idx += 1;
                        let p = match parse_printf_i64(p_arg) {
                            Ok(v) => v,
                            Err(e) => {
                                err_out.push_str(&e);
                                exit_code = 1;
                                0
                            }
                        };
                        if p < 0 {
                            None
                        } else if p as u64 > MAX_PRINTF_WIDTH as u64 {
                            return (
                                1,
                                String::new(),
                                format!("printf: precision exceeds maximum ({MAX_PRINTF_WIDTH})\n"),
                            );
                        } else {
                            Some(p as usize)
                        }
                    } else {
                        let mut p = 0usize;
                        while i < chars.len() && chars[i].is_ascii_digit() {
                            let d = chars[i] as usize - '0' as usize;
                            p = p.saturating_mul(10).saturating_add(d);
                            if p > MAX_PRINTF_WIDTH {
                                return (
                                    1,
                                    String::new(),
                                    format!(
                                        "printf: precision exceeds maximum ({MAX_PRINTF_WIDTH})\n"
                                    ),
                                );
                            }
                            i += 1;
                        }
                        Some(p)
                    }
                } else {
                    None
                };

                if i >= chars.len() {
                    return (
                        1,
                        out,
                        format!("{err_out}printf: missing conversion specifier\n"),
                    );
                }

                let spec = chars[i];
                i += 1;
                let val = rest.get(arg_idx).map(String::as_str).unwrap_or("");
                arg_idx += 1;

                match spec {
                    's' => {
                        out.push_str(&format_printf_str(val, width, prec, flags.left_align));
                    }
                    'b' => {
                        let (unescaped, stopped) = unescape_printf_b(val);
                        out.push_str(&format_printf_str(
                            &unescaped,
                            width,
                            prec,
                            flags.left_align,
                        ));
                        if stopped {
                            return (exit_code, out, err_out);
                        }
                    }
                    'd' | 'i' => {
                        let n = match parse_printf_i64(val) {
                            Ok(v) => v,
                            Err(e) => {
                                err_out.push_str(&e);
                                exit_code = 1;
                                0
                            }
                        };
                        let prefix = if n < 0 {
                            "-"
                        } else if flags.plus {
                            "+"
                        } else if flags.space {
                            " "
                        } else {
                            ""
                        };
                        let digits = if n == 0 && prec == Some(0) {
                            String::new()
                        } else {
                            n.unsigned_abs().to_string()
                        };
                        out.push_str(&format_printf_int(prefix, digits, width, prec, &flags));
                    }
                    'u' => {
                        let n = match parse_printf_u64(val) {
                            Ok(v) => v,
                            Err(e) => {
                                err_out.push_str(&e);
                                exit_code = 1;
                                0
                            }
                        };
                        let digits = if n == 0 && prec == Some(0) {
                            String::new()
                        } else {
                            n.to_string()
                        };
                        out.push_str(&format_printf_int("", digits, width, prec, &flags));
                    }
                    'o' => {
                        let n = match parse_printf_u64(val) {
                            Ok(v) => v,
                            Err(e) => {
                                err_out.push_str(&e);
                                exit_code = 1;
                                0
                            }
                        };
                        let mut digits = if n == 0 && prec == Some(0) {
                            String::new()
                        } else {
                            format!("{n:o}")
                        };
                        if flags.alt && !digits.starts_with('0') {
                            digits.insert(0, '0');
                        }
                        out.push_str(&format_printf_int("", digits, width, prec, &flags));
                    }
                    'x' | 'X' => {
                        let n = match parse_printf_u64(val) {
                            Ok(v) => v,
                            Err(e) => {
                                err_out.push_str(&e);
                                exit_code = 1;
                                0
                            }
                        };
                        let prefix = if flags.alt && n != 0 {
                            if spec == 'x' { "0x" } else { "0X" }
                        } else {
                            ""
                        };
                        let digits = if n == 0 && prec == Some(0) {
                            String::new()
                        } else if spec == 'x' {
                            format!("{n:x}")
                        } else {
                            format!("{n:X}")
                        };
                        out.push_str(&format_printf_int(prefix, digits, width, prec, &flags));
                    }
                    'f' | 'e' | 'g' => {
                        let trimmed = val.trim();
                        let n = if trimmed.is_empty() {
                            0.0
                        } else {
                            match trimmed.parse::<f64>() {
                                Ok(v) => v,
                                Err(_) => {
                                    err_out.push_str(&format!("printf: '{val}': invalid number\n"));
                                    exit_code = 1;
                                    0.0
                                }
                            }
                        };
                        out.push_str(&format_printf_float(n, spec, width, prec, &flags));
                    }
                    'c' => {
                        let c_str = val
                            .chars()
                            .next()
                            .map(|c| c.to_string())
                            .unwrap_or_default();
                        out.push_str(&format_printf_str(&c_str, width, None, flags.left_align));
                    }
                    other => {
                        return (
                            1,
                            out,
                            format!("{err_out}printf: '%{other}': invalid conversion specification\n"),
                        );
                    }
                }
                continue;
            }
            out.push(ch);
            i += 1;
        }
        if arg_idx >= rest.len() || arg_idx == start_arg_idx {
            break;
        }
    }

    (exit_code, out, err_out)
}

pub fn cmd_read_with_cursor(
    args: &[String],
    scoped_env: Option<&BTreeMap<String, String>>,
    write_env: &mut BTreeMap<String, String>,
    stdin: &str,
    cursor: Option<&Arc<Mutex<StdinCursor>>>,
) -> (i32, String, String) {
    let mut raw = false;
    let mut delim = '\n';
    let mut nchars: Option<usize> = None;
    let mut vars: Vec<String> = Vec::new();
    let mut end_of_opts = false;
    let mut i = 0;

    while i < args.len() {
        let arg = &args[i];
        if !end_of_opts && arg == "--" {
            end_of_opts = true;
            i += 1;
            continue;
        }
        if !end_of_opts && arg.starts_with('-') && arg.len() > 1 {
            let chars: Vec<char> = arg[1..].chars().collect();
            let mut j = 0;
            while j < chars.len() {
                match chars[j] {
                    'r' => {
                        raw = true;
                        j += 1;
                    }
                    'p' => {
                        if j + 1 >= chars.len() {
                            i += 1;
                            if i >= args.len() {
                                return (
                                    1,
                                    String::new(),
                                    "read: option requires an argument -- 'p'\n".to_string(),
                                );
                            }
                        }
                        break;
                    }
                    'd' => {
                        let d_str = if j + 1 < chars.len() {
                            chars[j + 1..].iter().collect::<String>()
                        } else {
                            i += 1;
                            if i >= args.len() {
                                return (
                                    1,
                                    String::new(),
                                    "read: option requires an argument -- 'd'\n".to_string(),
                                );
                            }
                            args[i].clone()
                        };
                        delim = d_str.chars().next().unwrap_or('\0');
                        break;
                    }
                    'n' => {
                        let n_str = if j + 1 < chars.len() {
                            chars[j + 1..].iter().collect::<String>()
                        } else {
                            i += 1;
                            if i >= args.len() {
                                return (
                                    1,
                                    String::new(),
                                    "read: option requires an argument -- 'n'\n".to_string(),
                                );
                            }
                            args[i].clone()
                        };
                        match n_str.parse::<usize>() {
                            Ok(n) => nchars = Some(n),
                            Err(_) => {
                                return (
                                    1,
                                    String::new(),
                                    format!("read: '{n_str}': invalid number\n"),
                                )
                            }
                        }
                        break;
                    }
                    other => {
                        return (
                            1,
                            String::new(),
                            format!("read: invalid option -- '{other}'\n"),
                        );
                    }
                }
            }
            i += 1;
            continue;
        }
        vars.push(arg.clone());
        i += 1;
    }

    for v in &vars {
        if !is_valid_assignment_name(v) {
            return (
                1,
                String::new(),
                format!("read: `{v}': not a valid identifier\n"),
            );
        }
    }

    let read_from_str = |data: &str, pos: &mut usize| -> (Vec<(char, bool)>, i32) {
        if nchars == Some(0) {
            return (Vec::new(), 0);
        }
        if *pos >= data.len() {
            return (Vec::new(), 1);
        }
        let mut buf: Vec<(char, bool)> = Vec::new();
        let mut count = 0usize;
        let mut completed = false;
        while *pos < data.len() {
            let Some(ch) = data[*pos..].chars().next() else {
                break;
            };
            *pos += ch.len_utf8();
            if !raw && ch == '\\' {
                if let Some(next_ch) = data[*pos..].chars().next() {
                    *pos += next_ch.len_utf8();
                    if next_ch == '\n' {
                        continue;
                    }
                    buf.push((next_ch, true));
                    count += 1;
                    if nchars.is_some_and(|n| count >= n) {
                        completed = true;
                        break;
                    }
                    continue;
                } else {
                    break;
                }
            }
            if ch == delim {
                completed = true;
                break;
            }
            buf.push((ch, false));
            count += 1;
            if nchars.is_some_and(|n| count >= n) {
                completed = true;
                break;
            }
        }
        let code = if completed { 0 } else { 1 };
        (buf, code)
    };

    let (record, exit_code) = if let Some(cur_arc) = cursor {
        let mut guard = cur_arc.lock().unwrap_or_else(|p| p.into_inner());
        let data = Arc::clone(&guard.data);
        read_from_str(&data, &mut guard.pos)
    } else {
        let mut local_pos = 0usize;
        read_from_str(stdin, &mut local_pos)
    };

    if vars.is_empty() {
        let val: String = record.into_iter().map(|(c, _)| c).collect();
        write_env.insert("REPLY".to_string(), val);
        return (exit_code, String::new(), String::new());
    }

    let ifs_owned = scoped_env
        .unwrap_or(write_env)
        .get("IFS")
        .cloned();
    let ifs = ifs_owned.as_deref().unwrap_or(" \t\n");
    if ifs.is_empty() {
        let val: String = record.into_iter().map(|(c, _)| c).collect();
        write_env.insert(vars[0].clone(), val);
        for v in &vars[1..] {
            write_env.insert(v.clone(), String::new());
        }
        return (exit_code, String::new(), String::new());
    }

    let is_ifs_ws = |c: char, escaped: bool| -> bool {
        !escaped && matches!(c, ' ' | '\t' | '\n') && ifs.contains(c)
    };
    let is_ifs_non_ws = |c: char, escaped: bool| -> bool {
        !escaped && !matches!(c, ' ' | '\t' | '\n') && ifs.contains(c)
    };
    let is_any_ifs = |c: char, escaped: bool| -> bool { is_ifs_ws(c, escaped) || is_ifs_non_ws(c, escaped) };

    let mut idx = 0usize;
    while idx < record.len() && is_ifs_ws(record[idx].0, record[idx].1) {
        idx += 1;
    }

    for var in &vars[..vars.len() - 1] {
        let mut field = String::new();
        while idx < record.len() && !is_any_ifs(record[idx].0, record[idx].1) {
            field.push(record[idx].0);
            idx += 1;
        }
        write_env.insert(var.clone(), field);

        while idx < record.len() && is_ifs_ws(record[idx].0, record[idx].1) {
            idx += 1;
        }
        if idx < record.len() && is_ifs_non_ws(record[idx].0, record[idx].1) {
            idx += 1;
            while idx < record.len() && is_ifs_ws(record[idx].0, record[idx].1) {
                idx += 1;
            }
        }
    }

    let mut end = record.len();
    while end > idx && is_ifs_ws(record[end - 1].0, record[end - 1].1) {
        end -= 1;
    }
    let remainder: String = record[idx..end].iter().map(|&(c, _)| c).collect();
    write_env.insert(vars[vars.len() - 1].clone(), remainder);

    (exit_code, String::new(), String::new())
}

fn cmd_env(env: &BTreeMap<String, String>) -> (i32, String, String) {
    let mut out = String::new();
    for (k, v) in env {
        out.push_str(&format!("{k}={v}\n"));
    }
    (0, out, String::new())
}

fn cmd_export(args: &[String], env: &mut BTreeMap<String, String>) -> (i32, String, String) {
    if args.is_empty() {
        let mut out = String::new();
        for (k, v) in env.iter() {
            out.push_str(&format!("export {k}=\"{v}\"\n"));
        }
        return (0, out, String::new());
    }

    let mut err_out = String::new();
    let mut code = 0;

    for arg in args {
        if let Some((name, val)) = arg.split_once('=') {
            if !is_valid_assignment_name(name) {
                err_out.push_str(&format!("export: `{arg}': not a valid identifier\n"));
                code = 1;
                continue;
            }
            env.insert(name.to_string(), val.to_string());
        } else if !is_valid_assignment_name(arg) {
            err_out.push_str(&format!("export: `{arg}': not a valid identifier\n"));
            code = 1;
        } else {
            env.entry(arg.clone()).or_default();
        }
    }

    (code, String::new(), err_out)
}

fn cmd_unset(args: &[String], env: &mut BTreeMap<String, String>) -> (i32, String, String) {
    for arg in args {
        env.remove(arg);
    }
    (0, String::new(), String::new())
}

pub(crate) struct WcOptions {
    pub show_lines: bool,
    pub show_words: bool,
    pub show_bytes: bool,
    pub show_chars: bool,
    pub files: Vec<String>,
}

pub(crate) fn parse_wc_args(args: &[String]) -> Result<WcOptions, String> {
    let mut show_lines = false;
    let mut show_words = false;
    let mut show_bytes = false;
    let mut show_chars = false;
    let mut files = Vec::new();
    let mut end_of_opts = false;

    for arg in args {
        if !end_of_opts && arg == "--" {
            end_of_opts = true;
            continue;
        }
        if !end_of_opts && arg.starts_with("--") {
            match arg.as_str() {
                "--lines" => show_lines = true,
                "--words" => show_words = true,
                "--bytes" => show_bytes = true,
                "--chars" => show_chars = true,
                _ => return Err(format!("wc: unrecognized option '{arg}'\n")),
            }
            continue;
        }
        if !end_of_opts && arg.starts_with('-') && arg.len() > 1 {
            for ch in arg[1..].chars() {
                match ch {
                    'l' => show_lines = true,
                    'w' => show_words = true,
                    'c' => show_bytes = true,
                    'm' => show_chars = true,
                    _ => return Err(format!("wc: invalid option -- '{ch}'\n")),
                }
            }
            continue;
        }
        files.push(arg.clone());
    }

    if !show_lines && !show_words && !show_bytes && !show_chars {
        show_lines = true;
        show_words = true;
        show_bytes = true;
    }

    Ok(WcOptions {
        show_lines,
        show_words,
        show_bytes,
        show_chars,
        files,
    })
}

pub(crate) fn format_wc_counts(
    l: u64,
    w: u64,
    b: u64,
    c: u64,
    opts: &WcOptions,
    label: Option<&str>,
) -> String {
    let mut cols = Vec::new();
    if opts.show_lines {
        cols.push(l.to_string());
    }
    if opts.show_words {
        cols.push(w.to_string());
    }
    if opts.show_bytes {
        cols.push(b.to_string());
    }
    if opts.show_chars {
        cols.push(c.to_string());
    }
    let mut line = cols.join(" ");
    if let Some(lbl) = label {
        line.push(' ');
        line.push_str(lbl);
    }
    line.push('\n');
    line
}

fn cmd_wc(
    args: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
    stdout_sink: Option<&mut dyn OutputSink>,
) -> (i32, String, String) {
    let opts = match parse_wc_args(args) {
        Ok(o) => o,
        Err(e) => return (1, String::new(), e),
    };

    let targets: Vec<String> = if opts.files.is_empty() {
        vec!["-".to_string()]
    } else {
        opts.files.clone()
    };

    let mut local_sink = if stdout_sink.is_none() {
        Some(BoundedStringSink::default_bounded())
    } else {
        None
    };
    let sink: &mut dyn OutputSink = match stdout_sink {
        Some(s) => s,
        None => local_sink.as_mut().unwrap(),
    };

    let mut err_out = String::new();
    let mut code = 0;
    let mut total_l = 0u64;
    let mut total_w = 0u64;
    let mut total_b = 0u64;
    let mut total_c = 0u64;
    let mut buf = [0u8; 64 * 1024];

    for raw in &targets {
        if interrupt_flag.load(Ordering::SeqCst) {
            return handle_builtin_sink_err("wc", SinkError::Interrupted, err_out, local_sink);
        }
        let mut counter = WcCountingSink::new();
        if raw == "-" {
            let _ = counter.write_str(stdin);
        } else {
            let path = match sandbox.resolve_path(cwd, raw) {
                Ok(p) => p,
                Err(err) => {
                    err_out.push_str(&format!("wc: {err}\n"));
                    code = 1;
                    continue;
                }
            };
            if path.is_dir() {
                err_out.push_str(&format!("wc: {raw}: Is a directory\n"));
                code = 1;
                continue;
            }
            let mut file = match fs::File::open(&path) {
                Ok(f) => f,
                Err(err) => {
                    err_out.push_str(&format!("wc: {raw}: {err}\n"));
                    code = 1;
                    continue;
                }
            };
            let mut read_err = false;
            loop {
                if interrupt_flag.load(Ordering::SeqCst) {
                    return handle_builtin_sink_err(
                        "wc",
                        SinkError::Interrupted,
                        err_out,
                        local_sink,
                    );
                }
                match file.read(&mut buf) {
                    Ok(0) => break,
                    Ok(n) => {
                        let _ = counter.write_bytes(&buf[..n]);
                    }
                    Err(err) => {
                        err_out.push_str(&format!("wc: {raw}: {err}\n"));
                        code = 1;
                        read_err = true;
                        break;
                    }
                }
            }
            if read_err {
                continue;
            }
        }
        counter.finish();
        total_l = total_l.saturating_add(counter.lines);
        total_w = total_w.saturating_add(counter.words);
        total_b = total_b.saturating_add(counter.bytes);
        total_c = total_c.saturating_add(counter.chars);

        let lbl = if opts.files.is_empty() {
            None
        } else {
            Some(raw.as_str())
        };
        let line = format_wc_counts(
            counter.lines,
            counter.words,
            counter.bytes,
            counter.chars,
            &opts,
            lbl,
        );
        if let Err(e) = sink.write_str(&line) {
            return handle_builtin_sink_err("wc", e, err_out, local_sink);
        }
    }

    if targets.len() > 1 {
        let total_line = format_wc_counts(
            total_l,
            total_w,
            total_b,
            total_c,
            &opts,
            Some("total"),
        );
        if let Err(e) = sink.write_str(&total_line) {
            return handle_builtin_sink_err("wc", e, err_out, local_sink);
        }
    }

    finish_sink_cmd("wc", code, err_out, local_sink)
}

#[derive(Clone, Copy)]
struct SortKeyPos {
    field: usize,
    char_offset: Option<usize>,
    numeric: bool,
    reverse: bool,
    ignore_case: bool,
    ignore_blanks: bool,
}

#[derive(Clone, Copy)]
struct SortKeySpec {
    start: SortKeyPos,
    end: Option<SortKeyPos>,
}

fn parse_sort_key_pos(raw: &str, full_spec: &str) -> Result<SortKeyPos, String> {
    let mut i = 0usize;
    let bytes = raw.as_bytes();
    while i < bytes.len() && bytes[i].is_ascii_digit() {
        i += 1;
    }
    if i == 0 {
        return Err(format!("sort: invalid key specification '{full_spec}'\n"));
    }
    let field = raw[..i]
        .parse::<usize>()
        .ok()
        .filter(|&v| v >= 1)
        .ok_or_else(|| format!("sort: invalid field number in '{full_spec}'\n"))?;

    let mut char_offset = None;
    if i < bytes.len() && bytes[i] == b'.' {
        i += 1;
        let c_start = i;
        while i < bytes.len() && bytes[i].is_ascii_digit() {
            i += 1;
        }
        if i == c_start {
            return Err(format!("sort: invalid char offset in '{full_spec}'\n"));
        }
        let c = raw[c_start..i]
            .parse::<usize>()
            .map_err(|_| format!("sort: invalid char offset in '{full_spec}'\n"))?;
        char_offset = Some(c);
    }

    let mut pos = SortKeyPos {
        field,
        char_offset,
        numeric: false,
        reverse: false,
        ignore_case: false,
        ignore_blanks: false,
    };

    for ch in raw[i..].chars() {
        match ch {
            'n' => pos.numeric = true,
            'r' => pos.reverse = true,
            'f' => pos.ignore_case = true,
            'b' => pos.ignore_blanks = true,
            _ => return Err(format!("sort: invalid key option '{ch}' in '{full_spec}'\n")),
        }
    }

    Ok(pos)
}

fn parse_sort_key_spec(spec: &str) -> Result<SortKeySpec, String> {
    if let Some((a, b)) = spec.split_once(',') {
        let start = parse_sort_key_pos(a, spec)?;
        let end = parse_sort_key_pos(b, spec)?;
        Ok(SortKeySpec {
            start,
            end: Some(end),
        })
    } else {
        Ok(SortKeySpec {
            start: parse_sort_key_pos(spec, spec)?,
            end: None,
        })
    }
}

fn split_sort_fields(line: &str, sep: Option<char>) -> Vec<(usize, usize)> {
    let mut fields = Vec::new();
    if let Some(delim) = sep {
        let mut start = 0usize;
        for (idx, ch) in line.char_indices() {
            if ch == delim {
                fields.push((start, idx));
                start = idx + ch.len_utf8();
            }
        }
        fields.push((start, line.len()));
        return fields;
    }

    let bytes = line.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() {
        let f_start = i;
        while i < bytes.len() && matches!(bytes[i], b' ' | b'\t') {
            i += 1;
        }
        while i < bytes.len() && !matches!(bytes[i], b' ' | b'\t') {
            i += 1;
        }
        fields.push((f_start, i));
    }
    fields
}

fn resolve_char_boundary(s: &str, char_count: usize) -> usize {
    if char_count == 0 {
        return 0;
    }
    s.char_indices()
        .nth(char_count)
        .map(|(idx, _)| idx)
        .unwrap_or(s.len())
}

fn extract_sort_key<'a>(
    line: &'a str,
    spec: &SortKeySpec,
    sep: Option<char>,
    global_blanks: bool,
) -> &'a str {
    let fields = split_sort_fields(line, sep);
    let Some(&(f1_start, f1_end)) = fields.get(spec.start.field - 1) else {
        return "";
    };
    let mut start_byte = f1_start;
    if spec.start.ignore_blanks || global_blanks {
        while start_byte < f1_end && matches!(line.as_bytes()[start_byte], b' ' | b'\t') {
            start_byte += 1;
        }
    }
    let c1 = spec.start.char_offset.unwrap_or(1).saturating_sub(1);
    start_byte += resolve_char_boundary(&line[start_byte..f1_end], c1);

    let end_byte = match spec.end {
        None => line.len(),
        Some(end_pos) => {
            if let Some(&(f2_start, f2_end)) = fields.get(end_pos.field - 1) {
                match end_pos.char_offset {
                    None | Some(0) => f2_end,
                    Some(c2) => {
                        let mut s2 = f2_start;
                        if end_pos.ignore_blanks || global_blanks {
                            while s2 < f2_end && matches!(line.as_bytes()[s2], b' ' | b'\t') {
                                s2 += 1;
                            }
                        }
                        s2 + resolve_char_boundary(&line[s2..f2_end], c2)
                    }
                }
            } else {
                line.len()
            }
        }
    };

    if start_byte >= end_byte {
        ""
    } else {
        &line[start_byte..end_byte]
    }
}

fn parse_sort_number(s: &str) -> f64 {
    let trimmed = s.trim_start_matches([' ', '\t']);
    let bytes = trimmed.as_bytes();
    if bytes.is_empty() {
        return 0.0;
    }
    let mut i = 0;
    if matches!(bytes[i], b'+' | b'-') {
        i += 1;
    }
    let mut saw_digit = false;
    while i < bytes.len() && bytes[i].is_ascii_digit() {
        saw_digit = true;
        i += 1;
    }
    if i < bytes.len() && bytes[i] == b'.' {
        i += 1;
        while i < bytes.len() && bytes[i].is_ascii_digit() {
            saw_digit = true;
            i += 1;
        }
    }
    if !saw_digit {
        return 0.0;
    }
    trimmed[..i].parse::<f64>().unwrap_or(0.0)
}

fn compare_sort_slice(
    a: &str,
    b: &str,
    numeric: bool,
    ignore_case: bool,
    reverse: bool,
) -> std::cmp::Ordering {
    let ord = if numeric {
        let na = parse_sort_number(a);
        let nb = parse_sort_number(b);
        na.partial_cmp(&nb).unwrap_or(std::cmp::Ordering::Equal)
    } else if ignore_case {
        a.to_lowercase().cmp(&b.to_lowercase())
    } else {
        a.cmp(b)
    };
    if reverse { ord.reverse() } else { ord }
}

fn cmd_sort(
    args: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
) -> (i32, String, String) {
    let mut reverse = false;
    let mut unique = false;
    let mut numeric = false;
    let mut ignore_case = false;
    let mut ignore_blanks = false;
    let mut sep: Option<char> = None;
    let mut keys: Vec<SortKeySpec> = Vec::new();
    let mut files = Vec::new();
    let mut end_of_opts = false;
    let mut i = 0;

    while i < args.len() {
        let arg = &args[i];
        if !end_of_opts && arg == "--" {
            end_of_opts = true;
            i += 1;
            continue;
        }
        if !end_of_opts && arg.starts_with("--") {
            match arg.as_str() {
                "--reverse" => reverse = true,
                "--unique" => unique = true,
                "--numeric-sort" => numeric = true,
                "--ignore-case" => ignore_case = true,
                "--key" => {
                    i += 1;
                    if i >= args.len() {
                        return (
                            1,
                            String::new(),
                            "sort: option '--key' requires an argument\n".to_string(),
                        );
                    }
                    match parse_sort_key_spec(&args[i]) {
                        Ok(k) => keys.push(k),
                        Err(e) => return (1, String::new(), e),
                    }
                }
                "--field-separator" => {
                    i += 1;
                    if i >= args.len() {
                        return (
                            1,
                            String::new(),
                            "sort: option '--field-separator' requires an argument\n".to_string(),
                        );
                    }
                    let mut sc = args[i].chars();
                    match (sc.next(), sc.next()) {
                        (Some(ch), None) => sep = Some(ch),
                        _ => {
                            return (
                                1,
                                String::new(),
                                format!("sort: multi-character tab '{}'\n", args[i]),
                            )
                        }
                    }
                }
                s if s.starts_with("--key=") => {
                    let val = s.strip_prefix("--key=").unwrap_or("");
                    match parse_sort_key_spec(val) {
                        Ok(k) => keys.push(k),
                        Err(e) => return (1, String::new(), e),
                    }
                }
                s if s.starts_with("--field-separator=") => {
                    let val = s.strip_prefix("--field-separator=").unwrap_or("");
                    let mut sc = val.chars();
                    match (sc.next(), sc.next()) {
                        (Some(ch), None) => sep = Some(ch),
                        _ => {
                            return (
                                1,
                                String::new(),
                                format!("sort: multi-character tab '{val}'\n"),
                            )
                        }
                    }
                }
                _ => {
                    return (
                        1,
                        String::new(),
                        format!("sort: unrecognized option '{arg}'\n"),
                    );
                }
            }
            i += 1;
            continue;
        }
        if !end_of_opts && arg.starts_with('-') && arg.len() > 1 {
            let chars: Vec<char> = arg[1..].chars().collect();
            let mut j = 0;
            while j < chars.len() {
                match chars[j] {
                    'r' => reverse = true,
                    'u' => unique = true,
                    'n' => numeric = true,
                    'f' => ignore_case = true,
                    'b' => ignore_blanks = true,
                    's' => {}
                    't' => {
                        let sep_str = if j + 1 < chars.len() {
                            chars[j + 1..].iter().collect::<String>()
                        } else {
                            i += 1;
                            if i >= args.len() {
                                return (
                                    1,
                                    String::new(),
                                    "sort: option requires an argument -- 't'\n".to_string(),
                                );
                            }
                            args[i].clone()
                        };
                        let mut sc = sep_str.chars();
                        match (sc.next(), sc.next()) {
                            (Some(ch), None) => sep = Some(ch),
                            _ => {
                                return (
                                    1,
                                    String::new(),
                                    format!("sort: multi-character tab '{sep_str}'\n"),
                                )
                            }
                        }
                        break;
                    }
                    'k' => {
                        let key_str = if j + 1 < chars.len() {
                            chars[j + 1..].iter().collect::<String>()
                        } else {
                            i += 1;
                            if i >= args.len() {
                                return (
                                    1,
                                    String::new(),
                                    "sort: option requires an argument -- 'k'\n".to_string(),
                                );
                            }
                            args[i].clone()
                        };
                        match parse_sort_key_spec(&key_str) {
                            Ok(k) => keys.push(k),
                            Err(e) => return (1, String::new(), e),
                        }
                        break;
                    }
                    other => {
                        return (
                            1,
                            String::new(),
                            format!("sort: invalid option -- '{other}'\n"),
                        )
                    }
                }
                j += 1;
            }
            i += 1;
            continue;
        }
        files.push(arg.clone());
        i += 1;
    }

    let (mut code, items, mut err_out) = read_inputs(&files, stdin, cwd, sandbox, "sort");
    let mut lines: Vec<String> = Vec::new();
    for (_, content) in items {
        lines.extend(content.lines().map(ToString::to_string));
    }

    let compare_lines = |a: &str, b: &str, for_dedup: bool| -> std::cmp::Ordering {
        if keys.is_empty() {
            let ka = if ignore_blanks {
                a.trim_start_matches([' ', '\t'])
            } else {
                a
            };
            let kb = if ignore_blanks {
                b.trim_start_matches([' ', '\t'])
            } else {
                b
            };
            let ord = compare_sort_slice(ka, kb, numeric, ignore_case, reverse);
            if ord != std::cmp::Ordering::Equal || for_dedup {
                return ord;
            }
            return if reverse { b.cmp(a) } else { a.cmp(b) };
        }

        for spec in &keys {
            let ka = extract_sort_key(a, spec, sep, ignore_blanks);
            let kb = extract_sort_key(b, spec, sep, ignore_blanks);
            let end_flags = spec.end.as_ref();
            let k_has_opts = spec.start.numeric
                || spec.start.reverse
                || spec.start.ignore_case
                || end_flags.is_some_and(|e| e.numeric || e.reverse || e.ignore_case);
            let k_num = spec.start.numeric
                || end_flags.is_some_and(|e| e.numeric)
                || (!k_has_opts && numeric);
            let k_ci = spec.start.ignore_case
                || end_flags.is_some_and(|e| e.ignore_case)
                || ignore_case;
            let k_rev = spec.start.reverse
                || end_flags.is_some_and(|e| e.reverse)
                || (!k_has_opts && reverse);

            let ord = compare_sort_slice(ka, kb, k_num, k_ci, k_rev);
            if ord != std::cmp::Ordering::Equal {
                return ord;
            }
        }

        if for_dedup {
            std::cmp::Ordering::Equal
        } else if reverse {
            b.cmp(a)
        } else {
            a.cmp(b)
        }
    };

    lines.sort_by(|a, b| compare_lines(a, b, false));
    if unique {
        lines.dedup_by(|a, b| compare_lines(a, b, true) == std::cmp::Ordering::Equal);
    }

    let mut out = lines.join("\n");
    if !out.is_empty() {
        out.push('\n');
    }
    if out.len() > MAX_OUTPUT_BYTES {
        let cut = floor_char_boundary(&out, MAX_OUTPUT_BYTES);
        out.truncate(cut);
        err_out.push_str(&format!(
            "sort: output truncated at {MAX_OUTPUT_BYTES} bytes\n"
        ));
        code = 1;
    }
    (code, out, err_out)
}

fn cmd_uniq(
    args: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
) -> (i32, String, String) {
    let mut count = false;
    let mut repeated_only = false;
    let mut unique_only = false;
    let mut ignore_case = false;
    let mut files = Vec::new();
    let mut end_of_opts = false;

    for arg in args {
        if !end_of_opts && arg == "--" {
            end_of_opts = true;
            continue;
        }
        if !end_of_opts {
            match arg.as_str() {
                "--count" => {
                    count = true;
                    continue;
                }
                "--repeated" => {
                    repeated_only = true;
                    continue;
                }
                "--unique" => {
                    unique_only = true;
                    continue;
                }
                "--ignore-case" => {
                    ignore_case = true;
                    continue;
                }
                _ => {}
            }
        }
        if !end_of_opts && arg.starts_with('-') && arg.len() > 1 {
            for ch in arg[1..].chars() {
                match ch {
                    'c' => count = true,
                    'd' => repeated_only = true,
                    'u' => unique_only = true,
                    'i' => ignore_case = true,
                    _ => return (1, String::new(), format!("uniq: invalid option -- '{ch}'\n")),
                }
            }
            continue;
        }
        files.push(arg.clone());
    }

    let (mut code, items, mut err_out) = read_inputs(&files, stdin, cwd, sandbox, "uniq");
    let combined: String = items.into_iter().map(|(_, s)| s).collect();

    let mut out = String::new();
    let mut prev: Option<&str> = None;
    let mut prev_key = String::new();
    let mut prev_count = 0usize;

    let emit = |out: &mut String, line: &str, cnt: usize| {
        let should_emit = match (repeated_only, unique_only) {
            (true, true) => false,
            (true, false) => cnt >= 2,
            (false, true) => cnt == 1,
            (false, false) => true,
        };
        if should_emit {
            if count {
                out.push_str(&format!("{cnt:>4} {line}\n"));
            } else {
                out.push_str(&format!("{line}\n"));
            }
        }
    };

    for line in combined.lines() {
        let key = if ignore_case {
            line.to_lowercase()
        } else {
            line.to_string()
        };
        if prev.is_some() && key == prev_key {
            prev_count += 1;
        } else {
            if let Some(p) = prev {
                emit(&mut out, p, prev_count);
            }
            prev = Some(line);
            prev_key = key;
            prev_count = 1;
        }
    }

    if let Some(p) = prev {
        emit(&mut out, p, prev_count);
    }

    if out.len() > MAX_OUTPUT_BYTES {
        let cut = floor_char_boundary(&out, MAX_OUTPUT_BYTES);
        out.truncate(cut);
        err_out.push_str(&format!(
            "uniq: output truncated at {MAX_OUTPUT_BYTES} bytes\n"
        ));
        code = 1;
    }

    (code, out, err_out)
}

fn parse_tr_single_char(chars: &[char], idx: usize) -> (char, usize) {
    if chars[idx] == '\\' && idx + 1 < chars.len() {
        let next = chars[idx + 1];
        match next {
            'a' => ('\x07', idx + 2),
            'b' => ('\x08', idx + 2),
            'f' => ('\x0c', idx + 2),
            'n' => ('\n', idx + 2),
            'r' => ('\r', idx + 2),
            't' => ('\t', idx + 2),
            'v' => ('\x0b', idx + 2),
            '\\' => ('\\', idx + 2),
            c if ('0'..='7').contains(&c) => {
                let mut j = idx + 1;
                let mut val = 0u32;
                let mut count = 0;
                while count < 3 && j < chars.len() && ('0'..='7').contains(&chars[j]) {
                    val = (val << 3) | (chars[j] as u32 - '0' as u32);
                    j += 1;
                    count += 1;
                }
                (char::from((val & 0xFF) as u8), j)
            }
            other => (other, idx + 2),
        }
    } else {
        (chars[idx], idx + 1)
    }
}

fn expand_tr_set(spec: &str) -> Result<Vec<char>, String> {
    let mut result = Vec::new();
    let chars: Vec<char> = spec.chars().collect();
    let mut i = 0;

    while i < chars.len() {
        if chars[i..].starts_with(&['[', ':']) {
            if let Some(end) = chars[i..].windows(2).position(|w| w == [':', ']']) {
                let class_name: String = chars[i + 2..i + end].iter().collect();
                match class_name.as_str() {
                    "lower" => result.extend('a'..='z'),
                    "upper" => result.extend('A'..='Z'),
                    "digit" => result.extend('0'..='9'),
                    "alpha" => {
                        result.extend('a'..='z');
                        result.extend('A'..='Z');
                    }
                    "alnum" => {
                        result.extend('0'..='9');
                        result.extend('A'..='Z');
                        result.extend('a'..='z');
                    }
                    "blank" => result.extend([' ', '\t']),
                    "space" => result.extend([' ', '\t', '\n', '\r', '\x0b', '\x0c']),
                    "xdigit" => {
                        result.extend('0'..='9');
                        result.extend('A'..='F');
                        result.extend('a'..='f');
                    }
                    "cntrl" => {
                        for b in 0u8..=31 {
                            result.push(char::from(b));
                        }
                        result.push('\x7f');
                    }
                    "print" => {
                        for b in 32u8..=126 {
                            result.push(char::from(b));
                        }
                    }
                    "graph" => {
                        for b in 33u8..=126 {
                            result.push(char::from(b));
                        }
                    }
                    "punct" => {
                        for b in 33u8..=126 {
                            let c = char::from(b);
                            if !c.is_ascii_alphanumeric() {
                                result.push(c);
                            }
                        }
                    }
                    other => {
                        return Err(format!("tr: invalid character class '[:{other}:]'\n"));
                    }
                }
                i += end + 2;
                continue;
            }
        }

        let (c, next_i) = parse_tr_single_char(&chars, i);
        if next_i < chars.len() && chars[next_i] == '-' && next_i + 1 < chars.len() {
            let (end_c, after_end) = parse_tr_single_char(&chars, next_i + 1);
            if c <= end_c {
                for ch in c..=end_c {
                    result.push(ch);
                }
                i = after_end;
                continue;
            }
        }

        result.push(c);
        i = next_i;
    }

    Ok(result)
}

fn cmd_tr(
    args: &[String],
    stdin: &str,
    stdout_sink: Option<&mut dyn OutputSink>,
) -> (i32, String, String) {
    let mut delete_mode = false;
    let mut squeeze_mode = false;
    let mut complement_mode = false;
    let mut sets = Vec::new();
    let mut end_of_opts = false;

    for arg in args {
        if !end_of_opts && arg == "--" {
            end_of_opts = true;
            continue;
        }
        if !end_of_opts && arg.starts_with("--") && sets.is_empty() {
            match arg.as_str() {
                "--delete" => delete_mode = true,
                "--squeeze-repeats" => squeeze_mode = true,
                "--complement" => complement_mode = true,
                _ => {
                    return (
                        1,
                        String::new(),
                        format!("tr: unrecognized option '{arg}'\n"),
                    );
                }
            }
            continue;
        }
        if !end_of_opts && arg.starts_with('-') && arg.len() > 1 && sets.is_empty() {
            for ch in arg[1..].chars() {
                match ch {
                    'd' => delete_mode = true,
                    's' => squeeze_mode = true,
                    'c' | 'C' => complement_mode = true,
                    _ => return (1, String::new(), format!("tr: invalid option -- '{ch}'\n")),
                }
            }
        } else {
            sets.push(arg.clone());
        }
    }

    if sets.is_empty() {
        return (1, String::new(), "tr: missing operand\n".to_string());
    }

    let raw_set1 = match expand_tr_set(&sets[0]) {
        Ok(s) => s,
        Err(e) => return (1, String::new(), e),
    };
    let set1_hash: HashSet<char> = raw_set1.iter().copied().collect();

    let mut local_sink = if stdout_sink.is_none() {
        Some(BoundedStringSink::bytes_bounded(MAX_OUTPUT_BYTES))
    } else {
        None
    };
    let sink: &mut dyn OutputSink = match stdout_sink {
        Some(s) => s,
        None => local_sink.as_mut().unwrap(),
    };

    let mut chunk_buf = String::with_capacity(4096);
    let flush_char = |ch: char, buf: &mut String, sink: &mut dyn OutputSink| -> Result<(), SinkError> {
        buf.push(ch);
        if buf.len() >= 4096 {
            let res = sink.write_str(buf);
            buf.clear();
            res
        } else {
            Ok(())
        }
    };

    if delete_mode {
        let mut last: Option<char> = None;
        for ch in stdin.chars() {
            let in_set1 = set1_hash.contains(&ch);
            if if complement_mode { !in_set1 } else { in_set1 } {
                continue;
            }
            if squeeze_mode && last == Some(ch) {
                continue;
            }
            last = Some(ch);
            if let Err(e) = flush_char(ch, &mut chunk_buf, sink) {
                return handle_builtin_sink_err("tr", e, String::new(), local_sink);
            }
        }
        if !chunk_buf.is_empty() {
            if let Err(e) = sink.write_str(&chunk_buf) {
                return handle_builtin_sink_err("tr", e, String::new(), local_sink);
            }
        }
        return finish_sink_cmd("tr", 0, String::new(), local_sink);
    }

    let set1: Vec<char> = if complement_mode {
        (0u8..=255u8)
            .map(char::from)
            .filter(|c| !set1_hash.contains(c))
            .collect()
    } else {
        raw_set1
    };

    if sets.len() < 2 {
        if squeeze_mode {
            let sq: HashSet<char> = set1.into_iter().collect();
            let mut last: Option<char> = None;
            for ch in stdin.chars() {
                if sq.contains(&ch) && last == Some(ch) {
                    continue;
                }
                last = Some(ch);
                if let Err(e) = flush_char(ch, &mut chunk_buf, sink) {
                    return handle_builtin_sink_err("tr", e, String::new(), local_sink);
                }
            }
            if !chunk_buf.is_empty() {
                if let Err(e) = sink.write_str(&chunk_buf) {
                    return handle_builtin_sink_err("tr", e, String::new(), local_sink);
                }
            }
            return finish_sink_cmd("tr", 0, String::new(), local_sink);
        }
        return (
            1,
            String::new(),
            "tr: missing operand after SET1\n".to_string(),
        );
    }

    let set2 = match expand_tr_set(&sets[1]) {
        Ok(s) => s,
        Err(e) => return (1, String::new(), e),
    };
    if set2.is_empty() {
        return (1, String::new(), "tr: empty replacement set\n".to_string());
    }

    let mut map = BTreeMap::new();
    let last_set2 = *set2.last().unwrap();
    for (idx, &ch) in set1.iter().enumerate() {
        let repl = set2.get(idx).copied().unwrap_or(last_set2);
        map.insert(ch, repl);
    }

    let sq_set: HashSet<char> = set2.into_iter().collect();
    let mut prev: Option<char> = None;
    for ch in stdin.chars() {
        let mapped = if complement_mode && !set1_hash.contains(&ch) && !map.contains_key(&ch) {
            last_set2
        } else {
            map.get(&ch).copied().unwrap_or(ch)
        };
        if squeeze_mode && sq_set.contains(&mapped) && prev == Some(mapped) {
            continue;
        }
        prev = Some(mapped);
        if let Err(e) = flush_char(mapped, &mut chunk_buf, sink) {
            return handle_builtin_sink_err("tr", e, String::new(), local_sink);
        }
    }
    if !chunk_buf.is_empty() {
        if let Err(e) = sink.write_str(&chunk_buf) {
            return handle_builtin_sink_err("tr", e, String::new(), local_sink);
        }
    }

    finish_sink_cmd("tr", 0, String::new(), local_sink)
}

fn posix_basename(path: &str, suffix: Option<&str>) -> String {
    if path.is_empty() {
        return String::new();
    }
    let trimmed = path.trim_end_matches('/');
    if trimmed.is_empty() {
        return "/".to_string();
    }
    let base = match trimmed.rsplit_once('/') {
        Some((_, b)) => b,
        None => trimmed,
    };
    if let Some(suf) = suffix {
        if !suf.is_empty() && base != suf && base.ends_with(suf) {
            return base[..base.len() - suf.len()].to_string();
        }
    }
    base.to_string()
}

fn cmd_basename(args: &[String]) -> (i32, String, String) {
    let mut multiple = false;
    let mut suffix: Option<String> = None;
    let mut names: Vec<String> = Vec::new();
    let mut end_of_opts = false;
    let mut i = 0;

    while i < args.len() {
        let arg = &args[i];
        if !end_of_opts && arg == "--" {
            end_of_opts = true;
            i += 1;
            continue;
        }
        if !end_of_opts {
            if arg == "--multiple" {
                multiple = true;
                i += 1;
                continue;
            }
            if let Some(s) = arg.strip_prefix("--suffix=") {
                suffix = Some(s.to_string());
                multiple = true;
                i += 1;
                continue;
            }
            if arg.starts_with('-') && arg.len() > 1 {
                let chars: Vec<char> = arg[1..].chars().collect();
                let mut j = 0;
                while j < chars.len() {
                    match chars[j] {
                        'a' => {
                            multiple = true;
                            j += 1;
                        }
                        's' => {
                            let suf = if j + 1 < chars.len() {
                                chars[j + 1..].iter().collect::<String>()
                            } else {
                                i += 1;
                                if i >= args.len() {
                                    return (
                                        1,
                                        String::new(),
                                        "basename: option requires an argument -- 's'\n".to_string(),
                                    );
                                }
                                args[i].clone()
                            };
                            suffix = Some(suf);
                            multiple = true;
                            break;
                        }
                        other => {
                            return (
                                1,
                                String::new(),
                                format!("basename: invalid option -- '{other}'\n"),
                            )
                        }
                    }
                }
                i += 1;
                continue;
            }
        }
        names.push(arg.clone());
        i += 1;
    }

    if names.is_empty() {
        return (1, String::new(), "basename: missing operand\n".to_string());
    }

    let mut out = String::new();
    if multiple {
        for n in &names {
            out.push_str(&posix_basename(n, suffix.as_deref()));
            out.push('\n');
        }
    } else if names.len() == 1 {
        out.push_str(&posix_basename(&names[0], suffix.as_deref()));
        out.push('\n');
    } else if names.len() == 2 {
        out.push_str(&posix_basename(&names[0], Some(names[1].as_str())));
        out.push('\n');
    } else {
        return (
            1,
            String::new(),
            format!("basename: extra operand '{}'\n", names[2]),
        );
    }

    (0, out, String::new())
}

fn posix_dirname(path: &str) -> String {
    if path.is_empty() {
        return ".".to_string();
    }
    let trimmed = path.trim_end_matches('/');
    if trimmed.is_empty() {
        return "/".to_string();
    }
    match trimmed.rsplit_once('/') {
        None => ".".to_string(),
        Some((parent, _)) => {
            let p = parent.trim_end_matches('/');
            if p.is_empty() {
                "/".to_string()
            } else {
                p.to_string()
            }
        }
    }
}

fn cmd_dirname(args: &[String]) -> (i32, String, String) {
    let mut paths = Vec::new();
    let mut end_of_opts = false;

    for arg in args {
        if !end_of_opts && arg == "--" {
            end_of_opts = true;
            continue;
        }
        if !end_of_opts && arg.starts_with('-') && arg.len() > 1 {
            return (1, String::new(), format!("dirname: invalid option '{arg}'\n"));
        }
        paths.push(arg.clone());
    }

    if paths.is_empty() {
        return (1, String::new(), "dirname: missing operand\n".to_string());
    }

    let mut out = String::new();
    for p in paths {
        out.push_str(&posix_dirname(&p));
        out.push('\n');
    }
    (0, out, String::new())
}

fn cmd_realpath(
    args: &[String],
    cwd: &Path,
    sandbox: &SandboxPolicy,
) -> (i32, String, String) {
    let mut paths = Vec::new();
    let mut end_of_opts = false;

    for arg in args {
        if !end_of_opts && arg == "--" {
            end_of_opts = true;
            continue;
        }
        if !end_of_opts && arg.starts_with('-') && arg.len() > 1 {
            for ch in arg[1..].chars() {
                match ch {
                    'e' => {}
                    _ => {
                        return (
                            1,
                            String::new(),
                            format!("realpath: invalid option -- '{ch}'\n"),
                        )
                    }
                }
            }
            continue;
        }
        paths.push(arg.clone());
    }

    if paths.is_empty() {
        return (1, String::new(), "realpath: missing operand\n".to_string());
    }

    let mut out = String::new();
    let mut err_out = String::new();
    let mut code = 0;

    for raw in paths {
        match sandbox.resolve_path(cwd, &raw) {
            Ok(resolved) => {
                if fs::symlink_metadata(&resolved).is_err() {
                    err_out.push_str(&format!("realpath: {raw}: No such file or directory\n"));
                    code = 1;
                    continue;
                }
                out.push_str(&resolved.to_string_lossy());
                out.push('\n');
            }
            Err(err) => {
                err_out.push_str(&format!("realpath: {err}\n"));
                code = 1;
            }
        }
    }

    (code, out, err_out)
}

#[cfg(unix)]
fn stat_mode_octal(meta: &fs::Metadata) -> u32 {
    use std::os::unix::fs::PermissionsExt;
    meta.permissions().mode() & 0o7777
}

#[cfg(not(unix))]
fn stat_mode_octal(meta: &fs::Metadata) -> u32 {
    if meta.permissions().readonly() {
        0o444
    } else if meta.is_dir() {
        0o755
    } else {
        0o644
    }
}

fn system_time_epoch_secs(t: Option<SystemTime>) -> u64 {
    t.and_then(|st| st.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn format_stat_line(fmt: &str, raw: &str, meta: &fs::Metadata) -> String {
    let ft = meta.file_type();
    let file_type_str = if ft.is_symlink() {
        "symbolic link"
    } else if ft.is_dir() {
        "directory"
    } else if ft.is_file() {
        "regular file"
    } else {
        "other"
    };
    let kind_ch = if ft.is_dir() {
        'd'
    } else if ft.is_symlink() {
        'l'
    } else {
        '-'
    };
    let perms_str = format!("{kind_ch}{}", format_unix_perms(meta));
    let mode_octal = format!("{:o}", stat_mode_octal(meta));
    let mtime_secs = system_time_epoch_secs(meta.modified().ok());
    let atime_secs = system_time_epoch_secs(meta.accessed().ok());
    let ctime_secs = system_time_epoch_secs(meta.created().ok());
    let mtime_human = meta
        .modified()
        .ok()
        .map(|t| {
            let dt: DateTime<Utc> = t.into();
            dt.format("%Y-%m-%d %H:%M:%S UTC").to_string()
        })
        .unwrap_or_else(|| "1970-01-01 00:00:00 UTC".to_string());

    let mut out = String::new();
    let chars: Vec<char> = fmt.chars().collect();
    let mut i = 0;
    while i < chars.len() {
        if chars[i] == '%' && i + 1 < chars.len() {
            i += 1;
            match chars[i] {
                's' => out.push_str(&meta.len().to_string()),
                'F' => out.push_str(file_type_str),
                'n' => out.push_str(raw),
                'N' => out.push_str(&format!("'{raw}'")),
                'a' => out.push_str(&mode_octal),
                'A' => out.push_str(&perms_str),
                'Y' => out.push_str(&mtime_secs.to_string()),
                'y' => out.push_str(&mtime_human),
                'X' => out.push_str(&atime_secs.to_string()),
                'Z' => out.push_str(&ctime_secs.to_string()),
                'b' => out.push_str(&meta.len().div_ceil(512).to_string()),
                '%' => out.push('%'),
                other => {
                    out.push('%');
                    out.push(other);
                }
            }
        } else {
            out.push(chars[i]);
        }
        i += 1;
    }
    out
}

fn cmd_stat(args: &[String], cwd: &Path, sandbox: &SandboxPolicy) -> (i32, String, String) {
    let mut fmt: Option<String> = None;
    let mut follow_links = false;
    let mut files = Vec::new();
    let mut end_of_opts = false;
    let mut i = 0;

    while i < args.len() {
        let arg = &args[i];
        if !end_of_opts && arg == "--" {
            end_of_opts = true;
            i += 1;
            continue;
        }
        if !end_of_opts {
            if let Some(f) = arg.strip_prefix("--format=") {
                fmt = Some(f.to_string());
                i += 1;
                continue;
            }
            if arg == "--format" || arg == "-c" || arg == "-f" {
                i += 1;
                if i >= args.len() {
                    return (
                        1,
                        String::new(),
                        format!("stat: option requires an argument -- '{arg}'\n"),
                    );
                }
                fmt = Some(args[i].clone());
                i += 1;
                continue;
            }
            if let Some(f) = arg.strip_prefix("-c").or_else(|| arg.strip_prefix("-f")) {
                if !f.is_empty() {
                    fmt = Some(f.to_string());
                    i += 1;
                    continue;
                }
            }
            if arg == "-L" || arg == "--dereference" {
                follow_links = true;
                i += 1;
                continue;
            }
            if arg.starts_with('-') && arg.len() > 1 {
                return (1, String::new(), format!("stat: invalid option '{arg}'\n"));
            }
        }
        files.push(arg.clone());
        i += 1;
    }

    if files.is_empty() {
        return (1, String::new(), "stat: missing operand\n".to_string());
    }

    let mut out = String::new();
    let mut err_out = String::new();
    let mut code = 0;

    for raw in files {
        let resolved = match sandbox.resolve_path(cwd, &raw) {
            Ok(p) => p,
            Err(err) => {
                err_out.push_str(&format!("stat: {err}\n"));
                code = 1;
                continue;
            }
        };
        let meta_res = if follow_links {
            fs::metadata(&resolved)
        } else {
            fs::symlink_metadata(&resolved)
        };
        let meta = match meta_res {
            Ok(m) => m,
            Err(err) => {
                err_out.push_str(&format!("stat: cannot stat '{raw}': {err}\n"));
                code = 1;
                continue;
            }
        };

        if let Some(ref f) = fmt {
            out.push_str(&format_stat_line(f, &raw, &meta));
            out.push('\n');
        } else {
            out.push_str(&format_stat_line(
                "  File: %n\n  Size: %s\tType: %F\nAccess: (%a/%A)\nModify: %y\n",
                &raw,
                &meta,
            ));
        }
    }

    (code, out, err_out)
}

fn cmd_seq(
    args: &[String],
    interrupt_flag: &AtomicBool,
    stdout_sink: Option<&mut dyn OutputSink>,
) -> (i32, String, String) {
    let mut sep = "\n".to_string();
    let mut equal_width = false;
    let mut nums: Vec<String> = Vec::new();
    let mut end_of_opts = false;
    let mut i = 0;

    while i < args.len() {
        let arg = &args[i];
        if !end_of_opts && arg == "--" {
            end_of_opts = true;
            i += 1;
            continue;
        }
        if !end_of_opts {
            if let Some(s) = arg.strip_prefix("--separator=") {
                sep = s.to_string();
                i += 1;
                continue;
            }
            if arg == "-s" || arg == "--separator" {
                i += 1;
                if i >= args.len() {
                    return (
                        1,
                        String::new(),
                        "seq: option requires an argument -- 's'\n".to_string(),
                    );
                }
                sep = args[i].clone();
                i += 1;
                continue;
            }
            if let Some(s) = arg.strip_prefix("-s") {
                sep = s.to_string();
                i += 1;
                continue;
            }
            if arg == "-w" || arg == "--equal-width" {
                equal_width = true;
                i += 1;
                continue;
            }
            if arg.starts_with('-') && arg.len() > 1 {
                let rest = &arg[1..];
                // Allow negative numbers like `-1` or `-0.5` as positional arguments.
                let is_neg_num = rest
                    .chars()
                    .next()
                    .is_some_and(|c| c.is_ascii_digit() || c == '.');
                if !is_neg_num {
                    return (1, String::new(), format!("seq: invalid option '{arg}'\n"));
                }
            }
        }
        nums.push(arg.clone());
        i += 1;
    }

    let (first_str, inc_str, last_str) = match nums.len() {
        0 => return (1, String::new(), "seq: missing operand\n".to_string()),
        1 => ("1", "1", nums[0].as_str()),
        2 => (nums[0].as_str(), "1", nums[1].as_str()),
        3 => (nums[0].as_str(), nums[1].as_str(), nums[2].as_str()),
        _ => {
            return (
                1,
                String::new(),
                format!("seq: extra operand '{}'\n", nums[3]),
            )
        }
    };

    let mut local_sink = if stdout_sink.is_none() {
        Some(BoundedStringSink::bytes_bounded(MAX_OUTPUT_BYTES))
    } else {
        None
    };
    let sink: &mut dyn OutputSink = match stdout_sink {
        Some(s) => s,
        None => local_sink.as_mut().unwrap(),
    };

    let all_int = !first_str.contains('.') && !inc_str.contains('.') && !last_str.contains('.');
    if all_int {
        let Ok(first) = first_str.parse::<i128>() else {
            return (
                1,
                String::new(),
                format!("seq: invalid floating point argument: '{first_str}'\n"),
            );
        };
        let Ok(inc) = inc_str.parse::<i128>() else {
            return (
                1,
                String::new(),
                format!("seq: invalid floating point argument: '{inc_str}'\n"),
            );
        };
        let Ok(last) = last_str.parse::<i128>() else {
            return (
                1,
                String::new(),
                format!("seq: invalid floating point argument: '{last_str}'\n"),
            );
        };
        if inc == 0 {
            return (1, String::new(), "seq: Zero increment\n".to_string());
        }
        if (inc > 0 && first > last) || (inc < 0 && first < last) {
            return finish_sink_cmd("seq", 0, String::new(), local_sink);
        }
        let steps = last.abs_diff(first) / inc.unsigned_abs();
        if steps >= MAX_SEQ_COUNT as u128 {
            return (
                1,
                String::new(),
                format!("seq: sequence length exceeds maximum ({MAX_SEQ_COUNT})\n"),
            );
        }
        let count = (steps + 1) as usize;
        let width = if equal_width {
            let w1 = first.to_string().len();
            let last_val = first + (count as i128 - 1) * inc;
            let w2 = last_val.to_string().len();
            w1.max(w2)
        } else {
            0
        };
        for idx in 0..count {
            if interrupt_flag.load(Ordering::SeqCst) {
                return handle_builtin_sink_err("seq", SinkError::Interrupted, String::new(), local_sink);
            }
            if sink.is_broken() {
                return handle_builtin_sink_err("seq", SinkError::BrokenPipe, String::new(), local_sink);
            }
            if idx > 0 {
                if let Err(e) = sink.write_str(&sep) {
                    return handle_builtin_sink_err("seq", e, String::new(), local_sink);
                }
            }
            let val = first + (idx as i128) * inc;
            let item = if equal_width {
                if val < 0 {
                    format!("-{:0>w$}", val.unsigned_abs(), w = width.saturating_sub(1))
                } else {
                    format!("{val:0>width$}")
                }
            } else {
                val.to_string()
            };
            if let Err(e) = sink.write_str(&item) {
                return handle_builtin_sink_err("seq", e, String::new(), local_sink);
            }
        }
        if count > 0 {
            if let Err(e) = sink.write_str("\n") {
                return handle_builtin_sink_err("seq", e, String::new(), local_sink);
            }
        }
        return finish_sink_cmd("seq", 0, String::new(), local_sink);
    }

    let Ok(first) = first_str.parse::<f64>() else {
        return (
            1,
            String::new(),
            format!("seq: invalid floating point argument: '{first_str}'\n"),
        );
    };
    let Ok(inc) = inc_str.parse::<f64>() else {
        return (
            1,
            String::new(),
            format!("seq: invalid floating point argument: '{inc_str}'\n"),
        );
    };
    let Ok(last) = last_str.parse::<f64>() else {
        return (
            1,
            String::new(),
            format!("seq: invalid floating point argument: '{last_str}'\n"),
        );
    };
    if !first.is_finite() || !inc.is_finite() || !last.is_finite() {
        return (1, String::new(), "seq: non-finite argument\n".to_string());
    }
    if inc == 0.0 {
        return (1, String::new(), "seq: Zero increment\n".to_string());
    }
    if (inc > 0.0 && first > last) || (inc < 0.0 && first < last) {
        return finish_sink_cmd("seq", 0, String::new(), local_sink);
    }

    let approx_count = ((last - first) / inc).floor() + 1.0;
    if !approx_count.is_finite() || approx_count > MAX_SEQ_COUNT as f64 {
        return (
            1,
            String::new(),
            format!("seq: sequence length exceeds maximum ({MAX_SEQ_COUNT})\n"),
        );
    }

    let dec_places = |s: &str| -> usize {
        s.split_once('.').map(|(_, frac)| frac.len()).unwrap_or(0)
    };
    let prec = dec_places(first_str)
        .max(dec_places(inc_str))
        .max(dec_places(last_str));

    let mut count = 0usize;
    let eps = inc.abs() * 1e-9;
    loop {
        if interrupt_flag.load(Ordering::SeqCst) {
            return handle_builtin_sink_err("seq", SinkError::Interrupted, String::new(), local_sink);
        }
        if sink.is_broken() {
            return handle_builtin_sink_err("seq", SinkError::BrokenPipe, String::new(), local_sink);
        }
        let val = first + (count as f64) * inc;
        let done = if inc > 0.0 {
            val > last + eps
        } else {
            val < last - eps
        };
        if done {
            break;
        }
        if count >= MAX_SEQ_COUNT {
            return (
                1,
                String::new(),
                format!("seq: sequence length exceeds maximum ({MAX_SEQ_COUNT})\n"),
            );
        }
        if count > 0 {
            if let Err(e) = sink.write_str(&sep) {
                return handle_builtin_sink_err("seq", e, String::new(), local_sink);
            }
        }
        let v_clean = if val.abs() < 1e-12 { 0.0 } else { val };
        if let Err(e) = sink.write_str(&format!("{v_clean:.prec$}")) {
            return handle_builtin_sink_err("seq", e, String::new(), local_sink);
        }
        count += 1;
    }
    if count > 0 {
        if let Err(e) = sink.write_str("\n") {
            return handle_builtin_sink_err("seq", e, String::new(), local_sink);
        }
    }
    finish_sink_cmd("seq", 0, String::new(), local_sink)
}

fn parse_cut_ranges(spec: &str) -> Result<Vec<(usize, Option<usize>)>, String> {
    let mut ranges = Vec::new();
    for part in spec.split(',') {
        let part = part.trim();
        if part.is_empty() {
            return Err(format!("cut: invalid list '{spec}'\n"));
        }
        if let Some((a, b)) = part.split_once('-') {
            let start = if a.is_empty() {
                1usize
            } else {
                a.parse::<usize>()
                    .map_err(|_| format!("cut: invalid field '{part}'\n"))?
            };
            let end = if b.is_empty() {
                None
            } else {
                Some(
                    b.parse::<usize>()
                        .map_err(|_| format!("cut: invalid field '{part}'\n"))?,
                )
            };
            if start == 0 {
                return Err("cut: fields are numbered from 1\n".to_string());
            }
            ranges.push((start, end));
        } else {
            let idx = part
                .parse::<usize>()
                .map_err(|_| format!("cut: invalid field '{part}'\n"))?;
            if idx == 0 {
                return Err("cut: fields are numbered from 1\n".to_string());
            }
            ranges.push((idx, Some(idx)));
        }
    }
    Ok(ranges)
}

fn index_in_ranges(one_based: usize, ranges: &[(usize, Option<usize>)]) -> bool {
    ranges
        .iter()
        .any(|&(s, e)| one_based >= s && e.is_none_or(|end| one_based <= end))
}

fn cmd_cut(
    args: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
    stdout_sink: Option<&mut dyn OutputSink>,
) -> (i32, String, String) {
    let mut delim = '\t';
    let mut fields_spec: Option<String> = None;
    let mut chars_spec: Option<String> = None;
    let mut files = Vec::new();

    let mut i = 0;
    while i < args.len() {
        let arg = &args[i];
        if arg == "-d" {
            i += 1;
            if i >= args.len() {
                return (
                    1,
                    String::new(),
                    "cut: option requires an argument -- 'd'\n".to_string(),
                );
            }
            delim = args[i].chars().next().unwrap_or('\t');
        } else if let Some(rest) = arg.strip_prefix("-d") {
            delim = rest.chars().next().unwrap_or('\t');
        } else if arg == "-f" {
            i += 1;
            if i >= args.len() {
                return (
                    1,
                    String::new(),
                    "cut: option requires an argument -- 'f'\n".to_string(),
                );
            }
            fields_spec = Some(args[i].clone());
        } else if let Some(rest) = arg.strip_prefix("-f") {
            fields_spec = Some(rest.to_string());
        } else if arg == "-c" {
            i += 1;
            if i >= args.len() {
                return (
                    1,
                    String::new(),
                    "cut: option requires an argument -- 'c'\n".to_string(),
                );
            }
            chars_spec = Some(args[i].clone());
        } else if let Some(rest) = arg.strip_prefix("-c") {
            chars_spec = Some(rest.to_string());
        } else if arg.starts_with('-') && arg.len() > 1 {
            return (1, String::new(), format!("cut: invalid option '{arg}'\n"));
        } else {
            files.push(arg.clone());
        }
        i += 1;
    }

    let (is_char_mode, spec) = match (chars_spec, fields_spec) {
        (Some(c), _) => (true, c),
        (None, Some(f)) => (false, f),
        (None, None) => {
            return (
                1,
                String::new(),
                "cut: you must specify a list of fields (-f) or characters (-c)\n".to_string(),
            )
        }
    };

    let ranges = match parse_cut_ranges(&spec) {
        Ok(r) => r,
        Err(err) => return (1, String::new(), err),
    };

    let targets: Vec<String> = if files.is_empty() {
        vec!["-".to_string()]
    } else {
        files
    };

    let mut local_sink = if stdout_sink.is_none() {
        Some(BoundedStringSink::bytes_bounded(MAX_OUTPUT_BYTES))
    } else {
        None
    };
    let sink: &mut dyn OutputSink = match stdout_sink {
        Some(s) => s,
        None => local_sink.as_mut().unwrap(),
    };

    let mut err_out = String::new();
    let mut code = 0;
    let mut line_buf = Vec::with_capacity(4096);

    let emit_cut_line = |line: &str, sink: &mut dyn OutputSink| -> Result<(), SinkError> {
        if is_char_mode {
            let selected: String = line
                .chars()
                .enumerate()
                .filter_map(|(idx, ch)| index_in_ranges(idx + 1, &ranges).then_some(ch))
                .collect();
            sink.write_line(&selected)
        } else if !line.contains(delim) {
            sink.write_line(line)
        } else {
            let selected: Vec<&str> = line
                .split(delim)
                .enumerate()
                .filter_map(|(idx, field)| index_in_ranges(idx + 1, &ranges).then_some(field))
                .collect();
            sink.write_line(&selected.join(&delim.to_string()))
        }
    };

    for raw in &targets {
        if interrupt_flag.load(Ordering::SeqCst) {
            return handle_builtin_sink_err("cut", SinkError::Interrupted, err_out, local_sink);
        }
        if sink.is_broken() {
            return handle_builtin_sink_err("cut", SinkError::BrokenPipe, err_out, local_sink);
        }
        if raw == "-" {
            for line in stdin.lines() {
                if let Err(e) = emit_cut_line(line, sink) {
                    return handle_builtin_sink_err("cut", e, err_out, local_sink);
                }
            }
            continue;
        }
        let path = match sandbox.resolve_path(cwd, raw) {
            Ok(p) => p,
            Err(err) => {
                err_out.push_str(&format!("cut: {err}\n"));
                code = 1;
                continue;
            }
        };
        if path.is_dir() {
            err_out.push_str(&format!("cut: {raw}: Is a directory\n"));
            code = 1;
            continue;
        }
        let file = match fs::File::open(&path) {
            Ok(f) => f,
            Err(err) => {
                err_out.push_str(&format!("cut: {raw}: {err}\n"));
                code = 1;
                continue;
            }
        };
        let mut reader = BufReader::with_capacity(64 * 1024, file);
        loop {
            if interrupt_flag.load(Ordering::SeqCst) {
                return handle_builtin_sink_err("cut", SinkError::Interrupted, err_out, local_sink);
            }
            match read_bounded_line(&mut reader, &mut line_buf, MAX_OUTPUT_BYTES) {
                Ok(status) => {
                    if status.eof {
                        break;
                    }
                    let s = String::from_utf8_lossy(&line_buf);
                    if let Err(e) = emit_cut_line(&s, sink) {
                        return handle_builtin_sink_err("cut", e, err_out, local_sink);
                    }
                }
                Err(io_e) => {
                    err_out.push_str(&format!("cut: {raw}: {io_e}\n"));
                    code = 1;
                    break;
                }
            }
        }
    }

    finish_sink_cmd("cut", code, err_out, local_sink)
}

fn cmd_which(args: &[String]) -> (i32, String, String) {
    if args.is_empty() {
        return (1, String::new(), String::new());
    }
    let mut out = String::new();
    let mut err_out = String::new();
    let mut code = 0;

    for name in args {
        if is_builtin(name) {
            out.push_str(&format!("{name}: shell built-in command\n"));
        } else if is_external_delegated(name) {
            out.push_str(&format!("/usr/local/bin/{name}\n"));
        } else {
            err_out.push_str(&format!("{name} not found\n"));
            code = 1;
        }
    }

    (code, out, err_out)
}

fn cmd_uname(args: &[String]) -> (i32, String, String) {
    let mut all = false;
    let mut sys = false;
    let mut node = false;
    let mut release = false;
    let mut machine = false;

    for arg in args {
        if arg.starts_with('-') && arg.len() > 1 {
            for ch in arg[1..].chars() {
                match ch {
                    'a' => all = true,
                    's' => sys = true,
                    'n' => node = true,
                    'r' => release = true,
                    'm' => machine = true,
                    _ => {
                        return (
                            1,
                            String::new(),
                            format!("uname: invalid option -- '{ch}'\n"),
                        )
                    }
                }
            }
        }
    }

    if !all && !sys && !node && !release && !machine {
        sys = true;
    }

    let mut parts = Vec::new();
    if all || sys {
        parts.push("Darwin");
    }
    if all || node {
        parts.push("vibearbor-ipad");
    }
    if all || release {
        parts.push("26.0.0");
    }
    if all || machine {
        parts.push("arm64");
    }

    (0, format!("{}\n", parts.join(" ")), String::new())
}

fn translate_gnu_date_format(fmt: &str) -> String {
    let mut out = String::with_capacity(fmt.len());
    let mut chars = fmt.chars();
    while let Some(c) = chars.next() {
        if c == '%' {
            match chars.next() {
                Some('%') => out.push_str("%%"),
                Some('N') => out.push_str("%9f"),
                Some(other) => {
                    out.push('%');
                    out.push(other);
                }
                None => out.push('%'),
            }
        } else {
            out.push(c);
        }
    }
    out
}

fn cmd_date(args: &[String]) -> (i32, String, String) {
    let mut utc = false;
    let mut format_str: Option<&str> = None;

    for arg in args {
        if arg == "-u" || arg == "--utc" {
            utc = true;
        } else if let Some(fmt) = arg.strip_prefix('+') {
            format_str = Some(fmt);
        } else {
            return (
                1,
                String::new(),
                format!("date: unsupported argument '{arg}'\n"),
            );
        }
    }

    let now = SystemTime::now();
    let _secs = now
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);

    let dt: DateTime<Utc> = now.into();
    let formatted = match format_str {
        Some(fmt) => {
            let mapped = translate_gnu_date_format(fmt);
            let items: Vec<Item<'_>> = StrftimeItems::new(&mapped).collect();
            if items.iter().any(|item| matches!(item, Item::Error)) {
                return (
                    1,
                    String::new(),
                    format!("date: unsupported format '{fmt}'\n"),
                );
            }
            let mut out = String::new();
            if FmtWrite::write_fmt(
                &mut out,
                format_args!("{}", dt.format_with_items(items.into_iter())),
            )
            .is_err()
            {
                return (
                    1,
                    String::new(),
                    format!("date: unsupported format '{fmt}'\n"),
                );
            }
            out
        }
        None => dt.format("%a %b %e %H:%M:%S UTC %Y").to_string(),
    };
    let _ = utc;

    (0, format!("{formatted}\n"), String::new())
}

fn cmd_help(args: &[String]) -> (i32, String, String) {
    if args.is_empty() {
        let msg = format!(
            "VibeArbor Shell\n\
             Built-ins: {}\n\
             Delegated tools: {}\n\
             Special variables: $?, $$, $PIPESTATUS (${{PIPESTATUS[n]}}, ${{PIPESTATUS[@]}}, ${{#PIPESTATUS[@]}}; see 'help set')\n\
             Tip: run 'help <command>' for details (e.g. 'help grep', 'help rg', 'help ls', 'help set'), or 'help limits' for active Jetsam/memory caps.\n",
            BUILTIN_CMDS.join(", "),
            EXTERNAL_DELEGATED_CMDS.join(", ")
        );
        return (0, msg, String::new());
    }

    let topic = args[0].as_str();
    let text = match topic {
        "limits" => format!(
            "VibeArbor Shell Jetsam & Memory Limits:\n\
             - Standard output cap: {MAX_OUTPUT_BYTES} bytes (1 MiB) / 10000 lines\n\
             - Search sliding-window chunk cap: 65536 bytes (64 KiB) with 4 KiB overlap\n\
               (no false negatives past 64 KiB; matched line display truncated at 64 KiB with marker)\n\
             - Search file argument cap (grep/rg): 16777216 bytes (16 MiB)\n\
             - Input redirection (< file) & buffered tool read cap (sort, uniq, sed, awk, diff, base64, text utils, jq input): {MAX_READ_FILE_BYTES} bytes (8 MiB)\n\
             - Streaming file-argument builtins (wc, cat, head, tail, sha256sum, shasum) read file\n\
               arguments directly in O(1) chunks without the 8 MiB '<' redirection cap.\n\
             - Pattern file cap (grep -f): 1048576 bytes (1 MiB)\n\
             - Pager (less/more) & jq output cap: 2097152 bytes (2 MiB)\n\
             - Sequence/item/loop limits: 100000 (seq, jq items, shell loops)\n\
             - Streaming pipelines (| head, | tail, | wc, | grep -q, | rg -q) run in bounded/O(1) RAM;\n\
               wc bypasses the 1 MiB output cap and counts arbitrarily large streams.\n\
             - Special variables: $? (last exit code), $$ (process id), $PIPESTATUS / ${{PIPESTATUS[n]}} / ${{PIPESTATUS[@]}} / ${{#PIPESTATUS[@]}} (pipeline stage exit codes; combine with 'set -o pipefail', see 'help set').\n\
             - Deliberately omitted: 'eval' and 'yes' (iPadOS sandbox/hang safety), 'exec' (zero-fork iPadOS sandbox), and 'exit'/'return' (in-process shell without standalone scripts/functions).\n"
        ),
        "grep" => {
            "grep: search text in files or standard input\n\
             Usage: grep [OPTION]... PATTERNS [FILE]...\n\
             Short options: -i, -n, -r/-R, -v, -l, -L, -F, -E, -I, -s, -x, -c, -o, -q, -w, -H, -h,\n\
                            -e PAT, -f FILE, -A N, -B N, -C N, -m N\n\
             Long options:  --ignore-case, --line-number, --recursive, --invert-match,\n\
                            --files-with-matches, --files-without-match, --fixed-strings,\n\
                            --extended-regexp, --binary-files=without-match, --no-messages,\n\
                            --line-regexp, --count, --only-matching, --quiet, --silent,\n\
                            --word-regexp, --with-filename, --no-filename, --regexp=PAT,\n\
                            --file=FILE, --after-context=N, --before-context=N, --context=N,\n\
                            --max-count=N, --include=GLOB, --exclude=GLOB, --exclude-dir=GLOB\n\
             Behavior vs rg: grep -r does NOT read .gitignore (so node_modules/dist/*.map are\n\
                            searched unless excluded with --exclude-dir/--exclude), and skips\n\
                            .git directories during recursion unless explicitly targeted.\n\
             Limits: 1 MiB / 10000 lines output cap (exit 2), 64 KiB sliding-window line matching\n\
                     (display truncated at 64 KiB), 16 MiB file cap, 1 MiB pattern file (-f) cap;\n\
                     binaries (NUL in first 8 KiB) are skipped (-a/--text is not supported).\n"
                .to_string()
        }
        "rg" => {
            "rg: recursive pattern search respecting .gitignore\n\
             Usage: rg [OPTION]... PATTERN [PATH]...\n\
             Options: -i/--ignore-case, -n/-N/--no-line-number, -l/--files-with-matches,\n\
                      -F/--fixed-strings, -v/--invert-match, -o/--only-matching,\n\
                      -q/--quiet/--silent, -c/--count, -w/--word-regexp, -e/--regexp,\n\
                      -t/--type, -g/--glob, -m/--max-count, -A/--after-context,\n\
                      -B/--before-context, -C/--context, --files, --hidden,\n\
                      --no-ignore, --no-ignore-vcs, -u/--unrestricted\n\
             Security & ignore rules: respects .gitignore by default; -u disables ignore files,\n\
                      -uu also searches hidden files. .git is ALWAYS excluded even with\n\
                      --hidden, --no-ignore, or -uu.\n\
             Limits: 1 MiB / 10000 lines output cap (exit 2), 64 KiB line cap, 16 MiB file cap.\n"
                .to_string()
        }
        "ls" => {
            "ls: list directory contents\n\
             Options: -l, -a/--all, -1, -C, -R/--recursive, -h/--human-readable,\n\
                      -r/--reverse, -t, -S, -d/--directory, -F/--classify\n\
             Limits: 1 MiB / 10000 lines output cap (streaming; pipes to head stop early).\n"
                .to_string()
        }
        "sort" => {
            "sort: sort lines of text files\n\
             Options: -r/--reverse, -u/--unique, -n/--numeric-sort, -f/--ignore-case,\n\
                      -b, -s, -k/--key=POS, -t/--field-separator=CHAR\n\
             Limits: 8 MiB cumulative input cap, 1 MiB output cap.\n"
                .to_string()
        }
        "wc" => {
            "wc: print newline, word, byte, and character counts\n\
             Options: -l/--lines, -w/--words, -c/--bytes, -m/--chars\n\
             Note: streams in O(1) memory and bypasses the 1 MiB output cap when counting.\n"
                .to_string()
        }
        "head" => {
            "head: output the first part of files\n\
             Options: -n/--lines=N, -c/--bytes=N (supports b/k/m suffixes), -N\n\
             Note: in pipelines (| head), stops the producer immediately once satisfied.\n"
                .to_string()
        }
        "tail" => {
            "tail: output the last part of files\n\
             Options: -n/--lines=N, -c/--bytes=N (supports b/k/m suffixes), -N\n\
             Note: streams in a bounded ring buffer capped at 1 MiB.\n"
                .to_string()
        }
        "tr" => {
            "tr: translate or delete characters from stdin\n\
             Options: -d/--delete, -s/--squeeze-repeats, -c/-C/--complement\n\
             Supports POSIX classes ([:lower:], [:digit:], etc.) and ranges.\n"
                .to_string()
        }
        "find" => {
            "find: search for files in a directory hierarchy\n\
             Predicates: -name, -iname, -path, -ipath, -type (f/d/l), -empty, -size,\n\
                         -mtime, -maxdepth, -mindepth, -depth, -prune, -print, -print0, -delete\n\
             Security: -delete refuses deleting sandbox root, protected DB, or .git paths.\n\
             Limits: 1 MiB / 10000 lines output cap (streaming).\n"
                .to_string()
        }
        "set" => {
            "set: display shell variables or configure shell options\n\
             Usage:\n\
               set                 List shell environment variables (sorted KEY=VALUE)\n\
               set -o              Print option states (pipefail on/off)\n\
               set +o              Print options as reusable commands (set -o/+o pipefail)\n\
               set -o pipefail     Pipeline returns rightmost non-zero exit code (or 0)\n\
               set +o pipefail     Pipeline returns last command exit code (default)\n\
             Pipeline status variable:\n\
               $PIPESTATUS         Exit code of first pipeline stage\n\
               ${PIPESTATUS[n]}    Exit code at 0-based index n (negative index counts from end, e.g. -1)\n\
               ${PIPESTATUS[@]}    All stage exit codes (word-per-element when double-quoted)\n\
               ${PIPESTATUS[*]}    All stage exit codes joined by first char of IFS (space if unset)\n\
               ${#PIPESTATUS[@]}   Number of stages in the last pipeline\n\
               Supports :-, -, :+, + parameter modifiers (e.g. ${PIPESTATUS[2]:-?}).\n"
                .to_string()
        }
        "cat" | "cut" | "uniq" | "sed" | "awk" | "diff" | "jq" | "less" | "more" | "tree"
        | "du" | "tee" => {
            format!(
                "{topic}: VibeArbor built-in utility (run 'help limits' for active Jetsam/memory caps).\n\
                 Protected writes: direct writes/modifications to .git (including .git/hooks) and internal DB paths are denied.\n"
            )
        }
        "eval" | "yes" => {
            format!(
                "{topic}: deliberately omitted in VibeArbor Shell for iPadOS sandbox safety and anti-hang guarantees.\n"
            )
        }
        "exit" | "return" | "exec" => {
            format!(
                "{topic}: deliberately omitted in VibeArbor Shell (in-process zero-fork iPadOS shell without standalone scripts/functions; see 'help limits').\n"
            )
        }
        _ if is_builtin(topic) => {
            format!("{topic}: VibeArbor built-in command (run 'help limits' for active Jetsam/memory caps).\n")
        }
        _ if is_external_delegated(topic) => {
            format!("{topic}: delegated external tool.\n")
        }
        _ => {
            return (
                1,
                String::new(),
                format!("help: no help topics match '{topic}'\n"),
            );
        }
    };
    (0, text, String::new())
}

fn cmd_docker_stub(cmd: &str) -> (i32, String, String) {
    let msg = format!(
        "{cmd}: unavailable on iPadOS — Docker containers and local VMs are not supported.\n\
         Use one of these supported alternatives instead:\n\
         - Local embedded database: bun:sqlite (built-in) or @electric-sql/pglite (PGlite WASM PostgreSQL)\n\
         - Remote database: configure DATABASE_URL in your project's .env file\n"
    );
    (1, String::new(), msg)
}

fn cmd_tee(
    args: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
) -> (i32, String, String) {
    let mut append = false;
    let mut files = Vec::new();
    let mut end_of_opts = false;

    for arg in args {
        if !end_of_opts && arg == "--" {
            end_of_opts = true;
            continue;
        }
        if !end_of_opts && arg.starts_with('-') && arg.len() > 1 {
            for ch in arg[1..].chars() {
                match ch {
                    'a' => append = true,
                    'i' => {}
                    _ => return (1, String::new(), format!("tee: invalid option -- '{ch}'\n")),
                }
            }
            continue;
        }
        files.push(arg.clone());
    }

    let mut err_out = String::new();
    let mut code = 0;

    for raw in files {
        let path = match sandbox.resolve_write_path(cwd, &raw) {
            Ok(p) => p,
            Err(err) => {
                err_out.push_str(&format!("tee: {err}\n"));
                code = 1;
                continue;
            }
        };
        let open_res = OpenOptions::new()
            .create(true)
            .write(true)
            .append(append)
            .truncate(!append)
            .open(&path);
        match open_res {
            Ok(mut f) => {
                if let Err(err) = f.write_all(stdin.as_bytes()) {
                    err_out.push_str(&format!("tee: {raw}: {err}\n"));
                    code = 1;
                }
            }
            Err(err) => {
                err_out.push_str(&format!("tee: {raw}: {err}\n"));
                code = 1;
            }
        }
    }

    (code, stdin.to_string(), err_out)
}

fn cmd_sleep(args: &[String], interrupt_flag: &AtomicBool) -> (i32, String, String) {
    let Some(raw) = args.first() else {
        return (1, String::new(), "sleep: missing operand\n".to_string());
    };
    let Some(dur) = parse_duration_arg(raw) else {
        return (
            1,
            String::new(),
            format!("sleep: invalid time interval '{raw}'\n"),
        );
    };
    let start = std::time::Instant::now();
    while start.elapsed() < dur {
        if interrupt_flag.load(Ordering::SeqCst) {
            return (130, String::new(), "Interrupted\n".to_string());
        }
        let remaining = dur.saturating_sub(start.elapsed());
        std::thread::sleep(remaining.min(std::time::Duration::from_millis(10)));
    }
    (0, String::new(), String::new())
}

pub fn parse_duration_arg(raw: &str) -> Option<std::time::Duration> {
    let s = raw.trim();
    if s.is_empty() {
        return None;
    }
    let (num_str, mult) = if let Some(v) = s.strip_suffix("ms") {
        (v, 0.001)
    } else if let Some(v) = s.strip_suffix('s') {
        (v, 1.0)
    } else if let Some(v) = s.strip_suffix('m') {
        (v, 60.0)
    } else if let Some(v) = s.strip_suffix('h') {
        (v, 3600.0)
    } else if let Some(v) = s.strip_suffix('d') {
        (v, 86400.0)
    } else {
        (s, 1.0)
    };
    let val: f64 = num_str.parse().ok()?;
    if !val.is_finite() || val < 0.0 {
        return None;
    }
    let secs = val * mult;
    if !secs.is_finite() || secs > 365.0 * 86400.0 {
        return None;
    }
    Some(std::time::Duration::from_secs_f64(secs))
}

fn cmd_test(
    args: &[String],
    bracket: bool,
    cwd: &Path,
    sandbox: &SandboxPolicy,
) -> (i32, String, String) {
    let expr_args = if bracket {
        if args.last().map(String::as_str) != Some("]") {
            return (2, String::new(), "[: missing `]'\n".to_string());
        }
        &args[..args.len() - 1]
    } else {
        args
    };

    if expr_args.is_empty() {
        return (1, String::new(), String::new());
    }

    match eval_test_slice(expr_args, cwd, sandbox) {
        Ok(true) => (0, String::new(), String::new()),
        Ok(false) => (1, String::new(), String::new()),
        Err(msg) => (
            2,
            String::new(),
            format!("{}: {msg}\n", if bracket { "[" } else { "test" }),
        ),
    }
}

fn is_unary_test_op(op: &str) -> bool {
    matches!(
        op,
        "-e" | "-f" | "-d" | "-s" | "-r" | "-w" | "-x" | "-L" | "-h" | "-z" | "-n"
    )
}

fn is_binary_test_op(op: &str) -> bool {
    matches!(
        op,
        "=" | "==" | "!=" | "-eq" | "-ne" | "-lt" | "-le" | "-gt" | "-ge"
    )
}

fn eval_test_unary(
    op: &str,
    arg: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
) -> Result<bool, String> {
    match op {
        "-z" => Ok(arg.is_empty()),
        "-n" => Ok(!arg.is_empty()),
        "-e" => Ok(sandbox
            .resolve_path(cwd, arg)
            .is_ok_and(|p| fs::metadata(&p).is_ok())),
        "-f" => Ok(sandbox
            .resolve_path(cwd, arg)
            .is_ok_and(|p| fs::metadata(&p).is_ok_and(|m| m.is_file()))),
        "-d" => Ok(sandbox
            .resolve_path(cwd, arg)
            .is_ok_and(|p| fs::metadata(&p).is_ok_and(|m| m.is_dir()))),
        "-s" => Ok(sandbox
            .resolve_path(cwd, arg)
            .is_ok_and(|p| fs::metadata(&p).is_ok_and(|m| m.len() > 0))),
        "-r" => Ok(sandbox
            .resolve_path(cwd, arg)
            .is_ok_and(|p| {
                if p.is_dir() {
                    fs::read_dir(&p).is_ok()
                } else {
                    fs::File::open(&p).is_ok()
                }
            })),
        "-w" => Ok(sandbox
            .resolve_path(cwd, arg)
            .is_ok_and(|p| fs::metadata(&p).is_ok_and(|m| !m.permissions().readonly()))),
        "-x" => Ok(sandbox.resolve_path(cwd, arg).is_ok_and(|p| {
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                fs::metadata(&p).is_ok_and(|m| (m.permissions().mode() & 0o111) != 0)
            }
            #[cfg(not(unix))]
            {
                fs::metadata(&p).is_ok()
            }
        })),
        "-L" | "-h" => {
            if sandbox.resolve_path(cwd, arg).is_err() {
                return Ok(false);
            }
            let raw_path = Path::new(arg);
            let Some(name) = raw_path.file_name() else {
                return Ok(false);
            };
            let parent_str = raw_path
                .parent()
                .map(|p| {
                    if p.as_os_str().is_empty() {
                        "."
                    } else {
                        p.to_str().unwrap_or(".")
                    }
                })
                .unwrap_or(".");
            let Ok(parent_resolved) = sandbox.resolve_path(cwd, parent_str) else {
                return Ok(false);
            };
            let link_path = parent_resolved.join(name);
            Ok(fs::symlink_metadata(&link_path).is_ok_and(|m| m.file_type().is_symlink()))
        }
        _ => Err(format!("unknown unary operator '{op}'")),
    }
}

fn eval_test_binary(lhs: &str, op: &str, rhs: &str) -> Result<bool, String> {
    match op {
        "=" | "==" => Ok(lhs == rhs),
        "!=" => Ok(lhs != rhs),
        "-eq" | "-ne" | "-lt" | "-le" | "-gt" | "-ge" => {
            let a = lhs
                .trim()
                .parse::<i64>()
                .map_err(|_| format!("integer expression expected: '{lhs}'"))?;
            let b = rhs
                .trim()
                .parse::<i64>()
                .map_err(|_| format!("integer expression expected: '{rhs}'"))?;
            Ok(match op {
                "-eq" => a == b,
                "-ne" => a != b,
                "-lt" => a < b,
                "-le" => a <= b,
                "-gt" => a > b,
                "-ge" => a >= b,
                _ => unreachable!(),
            })
        }
        _ => Err(format!("unknown binary operator '{op}'")),
    }
}

fn eval_test_slice(
    args: &[String],
    cwd: &Path,
    sandbox: &SandboxPolicy,
) -> Result<bool, String> {
    match args.len() {
        0 => return Ok(false),
        1 => return Ok(!args[0].is_empty()),
        2 => {
            if args[0] == "!" {
                return Ok(args[1].is_empty());
            }
            if is_unary_test_op(&args[0]) {
                return eval_test_unary(&args[0], &args[1], cwd, sandbox);
            }
        }
        3 => {
            if is_binary_test_op(&args[1]) {
                return eval_test_binary(&args[0], &args[1], &args[2]);
            }
            if args[0] == "!" {
                return Ok(!eval_test_slice(&args[1..], cwd, sandbox)?);
            }
            if args[0] == "(" && args[2] == ")" {
                return Ok(!args[1].is_empty());
            }
        }
        4 => {
            if args[0] == "!" {
                return Ok(!eval_test_slice(&args[1..], cwd, sandbox)?);
            }
            if args[0] == "(" && args[3] == ")" {
                return eval_test_slice(&args[1..3], cwd, sandbox);
            }
        }
        _ => {}
    }

    let mut parser = TestParser {
        args,
        pos: 0,
        cwd,
        sandbox,
    };
    let res = parser.parse_or()?;
    if parser.pos < parser.args.len() {
        return Err(format!("unexpected argument '{}'", parser.args[parser.pos]));
    }
    Ok(res)
}

struct TestParser<'a> {
    args: &'a [String],
    pos: usize,
    cwd: &'a Path,
    sandbox: &'a SandboxPolicy,
}

impl<'a> TestParser<'a> {
    fn peek(&self) -> Option<&str> {
        self.args.get(self.pos).map(String::as_str)
    }

    fn parse_or(&mut self) -> Result<bool, String> {
        let mut lhs = self.parse_and()?;
        while self.peek() == Some("-o") {
            self.pos += 1;
            let rhs = self.parse_and()?;
            lhs = lhs || rhs;
        }
        Ok(lhs)
    }

    fn parse_and(&mut self) -> Result<bool, String> {
        let mut lhs = self.parse_not()?;
        while self.peek() == Some("-a") {
            self.pos += 1;
            let rhs = self.parse_not()?;
            lhs = lhs && rhs;
        }
        Ok(lhs)
    }

    fn parse_not(&mut self) -> Result<bool, String> {
        if self.peek() == Some("!") {
            self.pos += 1;
            return Ok(!self.parse_not()?);
        }
        self.parse_primary()
    }

    fn parse_primary(&mut self) -> Result<bool, String> {
        let Some(tok) = self.peek().map(str::to_owned) else {
            return Err("expected expression".to_string());
        };
        if tok == "(" {
            self.pos += 1;
            let val = self.parse_or()?;
            if self.peek() != Some(")") {
                return Err("missing ')'".to_string());
            }
            self.pos += 1;
            return Ok(val);
        }
        if is_unary_test_op(&tok) && self.pos + 1 < self.args.len() {
            self.pos += 1;
            let operand = &self.args[self.pos];
            self.pos += 1;
            return eval_test_unary(&tok, operand, self.cwd, self.sandbox);
        }
        if self.pos + 2 < self.args.len() && is_binary_test_op(&self.args[self.pos + 1]) {
            let lhs = &self.args[self.pos];
            let op = &self.args[self.pos + 1];
            let rhs = &self.args[self.pos + 2];
            self.pos += 3;
            return eval_test_binary(lhs, op, rhs);
        }
        self.pos += 1;
        Ok(!tok.is_empty())
    }
}
