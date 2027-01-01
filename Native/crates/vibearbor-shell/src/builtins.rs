//! Pure-Rust built-in POSIX utilities, coreutils, `jq`, `rg`, and `docker` stub.

use std::collections::{BTreeMap, HashSet};
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use chrono::{DateTime, Utc};

use crate::jq;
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
    "env",
    "export",
    "unset",
    "wc",
    "sort",
    "uniq",
    "tr",
    "cut",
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
}

pub fn execute_builtin(
    cmd: &str,
    args: &[String],
    ctx: &mut BuiltinContext<'_>,
) -> (i32, String, String) {
    match cmd {
        "pwd" => (0, format!("{}\n", ctx.cwd.display()), String::new()),
        "cd" => cmd_cd(args, ctx.cwd, ctx.sandbox, ctx.env),
        "ls" => cmd_ls(args, ctx.cwd, ctx.sandbox, ctx.stdout_is_tty, ctx.interrupt_flag),
        "cat" => cmd_cat(args, ctx.stdin, ctx.cwd, ctx.sandbox),
        "head" => cmd_head(args, ctx.stdin, ctx.cwd, ctx.sandbox),
        "tail" => cmd_tail(args, ctx.stdin, ctx.cwd, ctx.sandbox),
        "less" | "more" => pager::run_less_or_more(cmd, args, ctx),
        "cp" => cmd_cp(args, ctx.cwd, ctx.sandbox, ctx.interrupt_flag),
        "mv" => cmd_mv(args, ctx.cwd, ctx.sandbox),
        "rm" => cmd_rm(args, ctx.cwd, ctx.sandbox, ctx.interrupt_flag),
        "mkdir" => cmd_mkdir(args, ctx.cwd, ctx.sandbox),
        "touch" => cmd_touch(args, ctx.cwd, ctx.sandbox),
        "echo" => cmd_echo(args),
        "printf" => cmd_printf(args),
        "env" => cmd_env(ctx.scoped_env),
        "export" => cmd_export(args, ctx.env),
        "unset" => cmd_unset(args, ctx.env),
        "wc" => cmd_wc(args, ctx.stdin, ctx.cwd, ctx.sandbox),
        "sort" => cmd_sort(args, ctx.stdin, ctx.cwd, ctx.sandbox),
        "uniq" => cmd_uniq(args, ctx.stdin, ctx.cwd, ctx.sandbox),
        "tr" => cmd_tr(args, ctx.stdin),
        "cut" => cmd_cut(args, ctx.stdin, ctx.cwd, ctx.sandbox),
        "grep" => search::run_grep(args, ctx.stdin, ctx.cwd, ctx.sandbox, ctx.interrupt_flag),
        "find" => search::run_find(args, ctx.cwd, ctx.sandbox, ctx.interrupt_flag),
        "which" => cmd_which(args),
        "uname" => cmd_uname(args),
        "date" => cmd_date(args),
        "true" => (0, String::new(), String::new()),
        "false" => (1, String::new(), String::new()),
        "clear" => (0, "\x1b[2J\x1b[H".to_string(), String::new()),
        "help" => cmd_help(),
        "rg" => search::run_rg(args, ctx.stdin, ctx.cwd, ctx.sandbox, ctx.interrupt_flag),
        "jq" => jq::run_jq(args, ctx.stdin, ctx.cwd, ctx.sandbox),
        "rtk" => crate::rtk::cmd_rtk(args, None),
        "docker" | "docker-compose" => cmd_docker_stub(cmd),
        "tee" => cmd_tee(args, ctx.stdin, ctx.cwd, ctx.sandbox),
        "test" => cmd_test(args, false, ctx.cwd, ctx.sandbox),
        "[" => cmd_test(args, true, ctx.cwd, ctx.sandbox),
        "diff" => crate::diff::run_diff(args, ctx.stdin, ctx.cwd, ctx.sandbox, ctx.interrupt_flag),
        "sed" => crate::sed::run_sed(args, ctx.stdin, ctx.cwd, ctx.sandbox, ctx.interrupt_flag),
        "awk" => crate::awk::run_awk(args, ctx.stdin, ctx.cwd, ctx.sandbox, ctx.interrupt_flag),
        "sleep" => cmd_sleep(args, ctx.interrupt_flag),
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

    let mut out = String::new();
    let mut err_out = String::new();
    let mut exit_code = 0;
    let multi = targets.len() > 1;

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
        emit_ls_items(&items, opts, &mut out);
        return (exit_code, out, err_out);
    }

    let mut printed_section = false;
    for raw in &targets {
        if interrupt_flag.load(Ordering::SeqCst) {
            return (130, out, "Interrupted\n".to_string());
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
            out.push_str(&format_ls_entry(raw, Some(&meta), opts));
            out.push('\n');
            printed_section = true;
            continue;
        }

        if let Err(interrupted) = ls_dir_visit(
            &path,
            raw,
            multi || opts.recursive,
            opts,
            sandbox,
            interrupt_flag,
            &mut printed_section,
            &mut out,
            &mut err_out,
            &mut exit_code,
        ) {
            if interrupted {
                return (130, out, "Interrupted\n".to_string());
            }
        }
    }

    (exit_code, out, err_out)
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
    out: &mut String,
    err_out: &mut String,
    exit_code: &mut i32,
) -> Result<(), bool> {
    if interrupt_flag.load(Ordering::SeqCst) {
        return Err(true);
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
        out.push('\n');
    }
    if show_header {
        out.push_str(&format!("{display}:\n"));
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
    emit_ls_items(&items, opts, out);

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

fn emit_ls_items(items: &[(String, Option<fs::Metadata>)], opts: LsOpts, out: &mut String) {
    if opts.long_fmt || opts.one_per_line {
        for (name, meta) in items {
            out.push_str(&format_ls_entry(name, meta.as_ref(), opts));
            out.push('\n');
        }
    } else if !items.is_empty() {
        let names: Vec<String> = items
            .iter()
            .map(|(name, meta)| format_ls_entry(name, meta.as_ref(), opts))
            .collect();
        out.push_str(&names.join("  "));
        out.push('\n');
    }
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
        return (0, vec![("-".to_string(), stdin.to_string())], String::new());
    }

    let mut items = Vec::new();
    let mut err_out = String::new();
    let mut code = 0;

    for raw in files {
        if raw == "-" {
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
        if path.is_dir() {
            err_out.push_str(&format!("{cmd_name}: {raw}: Is a directory\n"));
            code = 1;
            continue;
        }
        match fs::read(&path) {
            Ok(bytes) => items.push((raw.clone(), String::from_utf8_lossy(&bytes).into_owned())),
            Err(err) => {
                err_out.push_str(&format!("{cmd_name}: {raw}: {err}\n"));
                code = 1;
            }
        }
    }

    (code, items, err_out)
}

fn cmd_cat(
    args: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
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

    let (code, items, err_out) = read_inputs(&files, stdin, cwd, sandbox, "cat");
    let mut out = String::new();
    let mut line_no = 1usize;

    for (_, content) in items {
        if !number_lines {
            out.push_str(&content);
        } else {
            for line in content.split_inclusive('\n') {
                out.push_str(&format!("{line_no:>6}\t{line}"));
                line_no += 1;
            }
        }
    }

    (code, out, err_out)
}

fn parse_line_count_args(args: &[String], cmd_name: &str) -> Result<(usize, Vec<String>), String> {
    let mut count = 10usize;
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
        if !end_of_opts && arg == "-n" {
            i += 1;
            if i >= args.len() {
                return Err(format!("{cmd_name}: option requires an argument -- 'n'\n"));
            }
            count = args[i]
                .parse::<usize>()
                .map_err(|_| format!("{cmd_name}: invalid number of lines: '{}'\n", args[i]))?;
            i += 1;
            continue;
        }
        if !end_of_opts {
            if let Some(rest) = arg.strip_prefix("-n") {
                count = rest
                    .parse::<usize>()
                    .map_err(|_| format!("{cmd_name}: invalid number of lines: '{rest}'\n"))?;
                i += 1;
                continue;
            }
        }
        if !end_of_opts && arg.starts_with('-') && arg.len() > 1 {
            if let Ok(n) = arg[1..].parse::<usize>() {
                count = n;
                i += 1;
                continue;
            }
            return Err(format!("{cmd_name}: invalid option '{arg}'\n"));
        }
        files.push(arg.clone());
        i += 1;
    }

    Ok((count, files))
}

fn cmd_head(
    args: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
) -> (i32, String, String) {
    let (count, files) = match parse_line_count_args(args, "head") {
        Ok(v) => v,
        Err(err) => return (1, String::new(), err),
    };
    let (code, items, err_out) = read_inputs(&files, stdin, cwd, sandbox, "head");
    let multi = items.len() > 1;
    let mut out = String::new();

    for (idx, (label, content)) in items.iter().enumerate() {
        if multi {
            if idx > 0 {
                out.push('\n');
            }
            out.push_str(&format!("==> {label} <==\n"));
        }
        for line in content.split_inclusive('\n').take(count) {
            out.push_str(line);
        }
    }
    (code, out, err_out)
}

fn cmd_tail(
    args: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
) -> (i32, String, String) {
    let (count, files) = match parse_line_count_args(args, "tail") {
        Ok(v) => v,
        Err(err) => return (1, String::new(), err),
    };
    let (code, items, err_out) = read_inputs(&files, stdin, cwd, sandbox, "tail");
    let multi = items.len() > 1;
    let mut out = String::new();

    for (idx, (label, content)) in items.iter().enumerate() {
        if multi {
            if idx > 0 {
                out.push('\n');
            }
            out.push_str(&format!("==> {label} <==\n"));
        }
        let lines: Vec<&str> = content.split_inclusive('\n').collect();
        let skip = lines.len().saturating_sub(count);
        for line in &lines[skip..] {
            out.push_str(line);
        }
    }
    (code, out, err_out)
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
    let dst_path = match sandbox.resolve_path(cwd, &dst_raw) {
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
    let dst_path = match sandbox.resolve_path(cwd, &dst_raw) {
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
        let src_path = match sandbox.resolve_path(cwd, src_raw) {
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
        let path = match sandbox.resolve_path(cwd, &raw) {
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
        let path = match sandbox.resolve_path(cwd, &raw) {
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
        let path = match sandbox.resolve_path(cwd, raw) {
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

fn cmd_printf(args: &[String]) -> (i32, String, String) {
    let Some(fmt_raw) = args.first() else {
        return (
            1,
            String::new(),
            "printf: missing format string\n".to_string(),
        );
    };
    let rest = &args[1..];
    let mut out = String::new();
    let mut arg_idx = 0usize;

    loop {
        let start_arg_idx = arg_idx;
        let chars: Vec<char> = fmt_raw.chars().collect();
        let mut i = 0;
        while i < chars.len() {
            let ch = chars[i];
            if ch == '\\' {
                i += 1;
                if i < chars.len() {
                    match chars[i] {
                        'n' => out.push('\n'),
                        't' => out.push('\t'),
                        'r' => out.push('\r'),
                        '0' => out.push('\0'),
                        '\\' => out.push('\\'),
                        other => {
                            out.push('\\');
                            out.push(other);
                        }
                    }
                    i += 1;
                } else {
                    out.push('\\');
                }
                continue;
            }
            if ch == '%' {
                i += 1;
                if i < chars.len() && chars[i] == '%' {
                    out.push('%');
                    i += 1;
                    continue;
                }
                if i < chars.len() {
                    let spec = chars[i];
                    i += 1;
                    let val = rest.get(arg_idx).map(String::as_str).unwrap_or("");
                    arg_idx += 1;
                    match spec {
                        's' => out.push_str(val),
                        'b' => out.push_str(&unescape_c_escapes(val)),
                        'd' | 'i' => {
                            let n = val.trim().parse::<i64>().unwrap_or(0);
                            out.push_str(&n.to_string());
                        }
                        'u' => {
                            let n = val.trim().parse::<u64>().unwrap_or(0);
                            out.push_str(&n.to_string());
                        }
                        'x' => {
                            let n = val.trim().parse::<u64>().unwrap_or(0);
                            out.push_str(&format!("{n:x}"));
                        }
                        'X' => {
                            let n = val.trim().parse::<u64>().unwrap_or(0);
                            out.push_str(&format!("{n:X}"));
                        }
                        'c' => {
                            if let Some(c) = val.chars().next() {
                                out.push(c);
                            }
                        }
                        other => {
                            out.push('%');
                            out.push(other);
                        }
                    }
                    continue;
                }
            }
            out.push(ch);
            i += 1;
        }
        if arg_idx >= rest.len() || arg_idx == start_arg_idx {
            break;
        }
    }

    (0, out, String::new())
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

fn cmd_wc(
    args: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
) -> (i32, String, String) {
    let mut show_lines = false;
    let mut show_words = false;
    let mut show_bytes = false;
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
                    'l' => show_lines = true,
                    'w' => show_words = true,
                    'c' | 'm' => show_bytes = true,
                    _ => return (1, String::new(), format!("wc: invalid option -- '{ch}'\n")),
                }
            }
            continue;
        }
        files.push(arg.clone());
    }

    if !show_lines && !show_words && !show_bytes {
        show_lines = true;
        show_words = true;
        show_bytes = true;
    }

    let (code, items, err_out) = read_inputs(&files, stdin, cwd, sandbox, "wc");
    let mut out = String::new();
    let mut total_l = 0usize;
    let mut total_w = 0usize;
    let mut total_b = 0usize;

    let format_counts = |l: usize, w: usize, b: usize, label: Option<&str>| -> String {
        let mut cols = Vec::new();
        if show_lines {
            cols.push(l.to_string());
        }
        if show_words {
            cols.push(w.to_string());
        }
        if show_bytes {
            cols.push(b.to_string());
        }
        let mut line = cols.join(" ");
        if let Some(lbl) = label {
            line.push(' ');
            line.push_str(lbl);
        }
        line.push('\n');
        line
    };

    for (label, content) in &items {
        let lines = content.bytes().filter(|&b| b == b'\n').count();
        let words = content.split_whitespace().count();
        let bytes = content.len();
        total_l += lines;
        total_w += words;
        total_b += bytes;

        let lbl = if files.is_empty() {
            None
        } else {
            Some(label.as_str())
        };
        out.push_str(&format_counts(lines, words, bytes, lbl));
    }

    if items.len() > 1 {
        out.push_str(&format_counts(total_l, total_w, total_b, Some("total")));
    }

    (code, out, err_out)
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
                    'r' => reverse = true,
                    'u' => unique = true,
                    'n' => numeric = true,
                    _ => {
                        return (
                            1,
                            String::new(),
                            format!("sort: invalid option -- '{ch}'\n"),
                        )
                    }
                }
            }
            continue;
        }
        files.push(arg.clone());
    }

    let (code, items, err_out) = read_inputs(&files, stdin, cwd, sandbox, "sort");
    let mut lines: Vec<String> = Vec::new();
    for (_, content) in items {
        lines.extend(content.lines().map(ToString::to_string));
    }

    if numeric {
        lines.sort_by(|a, b| {
            let na = a.trim().parse::<f64>().unwrap_or(0.0);
            let nb = b.trim().parse::<f64>().unwrap_or(0.0);
            na.partial_cmp(&nb)
                .unwrap_or(std::cmp::Ordering::Equal)
                .then_with(|| a.cmp(b))
        });
    } else {
        lines.sort();
    }

    if reverse {
        lines.reverse();
    }
    if unique {
        lines.dedup();
    }

    let mut out = lines.join("\n");
    if !out.is_empty() {
        out.push('\n');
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
    let mut files = Vec::new();
    let mut end_of_opts = false;

    for arg in args {
        if !end_of_opts && arg == "--" {
            end_of_opts = true;
            continue;
        }
        if !end_of_opts && arg == "-c" {
            count = true;
            continue;
        }
        if !end_of_opts && arg.starts_with('-') && arg.len() > 1 {
            return (1, String::new(), format!("uniq: invalid option '{arg}'\n"));
        }
        files.push(arg.clone());
    }

    let (code, items, err_out) = read_inputs(&files, stdin, cwd, sandbox, "uniq");
    let combined: String = items.into_iter().map(|(_, s)| s).collect();

    let mut out = String::new();
    let mut prev: Option<&str> = None;
    let mut prev_count = 0usize;

    for line in combined.lines() {
        if prev == Some(line) {
            prev_count += 1;
        } else {
            if let Some(p) = prev {
                if count {
                    out.push_str(&format!("{prev_count:>4} {p}\n"));
                } else {
                    out.push_str(&format!("{p}\n"));
                }
            }
            prev = Some(line);
            prev_count = 1;
        }
    }

    if let Some(p) = prev {
        if count {
            out.push_str(&format!("{prev_count:>4} {p}\n"));
        } else {
            out.push_str(&format!("{p}\n"));
        }
    }

    (code, out, err_out)
}

fn expand_tr_set(spec: &str) -> Vec<char> {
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
                    "space" => result.extend([' ', '\t', '\n', '\r']),
                    _ => {}
                }
                i += end + 2;
                continue;
            }
        }
        let c = if chars[i] == '\\' && i + 1 < chars.len() {
            i += 1;
            match chars[i] {
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                other => other,
            }
        } else {
            chars[i]
        };

        if i + 2 < chars.len() && chars[i + 1] == '-' {
            let end_c = chars[i + 2];
            if c <= end_c {
                for ch in c..=end_c {
                    result.push(ch);
                }
                i += 3;
                continue;
            }
        }

        result.push(c);
        i += 1;
    }

    result
}

fn cmd_tr(args: &[String], stdin: &str) -> (i32, String, String) {
    let mut delete_mode = false;
    let mut squeeze_mode = false;
    let mut sets = Vec::new();

    for arg in args {
        if arg.starts_with('-') && arg.len() > 1 && sets.is_empty() {
            for ch in arg[1..].chars() {
                match ch {
                    'd' => delete_mode = true,
                    's' => squeeze_mode = true,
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

    let set1 = expand_tr_set(&sets[0]);
    if delete_mode {
        let del: HashSet<char> = set1.into_iter().collect();
        let mut out = String::with_capacity(stdin.len());
        let mut last: Option<char> = None;
        for ch in stdin.chars() {
            if del.contains(&ch) {
                continue;
            }
            if squeeze_mode && last == Some(ch) {
                continue;
            }
            last = Some(ch);
            out.push(ch);
        }
        return (0, out, String::new());
    }

    if sets.len() < 2 {
        if squeeze_mode {
            let sq: HashSet<char> = set1.into_iter().collect();
            let mut out = String::with_capacity(stdin.len());
            let mut last: Option<char> = None;
            for ch in stdin.chars() {
                if sq.contains(&ch) && last == Some(ch) {
                    continue;
                }
                last = Some(ch);
                out.push(ch);
            }
            return (0, out, String::new());
        }
        return (
            1,
            String::new(),
            "tr: missing operand after SET1\n".to_string(),
        );
    }

    let set2 = expand_tr_set(&sets[1]);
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
    let mut out = String::with_capacity(stdin.len());
    let mut prev: Option<char> = None;
    for ch in stdin.chars() {
        let mapped = map.get(&ch).copied().unwrap_or(ch);
        if squeeze_mode && sq_set.contains(&mapped) && prev == Some(mapped) {
            continue;
        }
        prev = Some(mapped);
        out.push(mapped);
    }

    (0, out, String::new())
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

    let (code, items, err_out) = read_inputs(&files, stdin, cwd, sandbox, "cut");
    let mut out = String::new();

    for (_, content) in items {
        for line in content.lines() {
            if is_char_mode {
                let selected: String = line
                    .chars()
                    .enumerate()
                    .filter_map(|(idx, ch)| index_in_ranges(idx + 1, &ranges).then_some(ch))
                    .collect();
                out.push_str(&selected);
                out.push('\n');
            } else if !line.contains(delim) {
                out.push_str(line);
                out.push('\n');
            } else {
                let selected: Vec<&str> = line
                    .split(delim)
                    .enumerate()
                    .filter_map(|(idx, field)| index_in_ranges(idx + 1, &ranges).then_some(field))
                    .collect();
                out.push_str(&selected.join(&delim.to_string()));
                out.push('\n');
            }
        }
    }

    (code, out, err_out)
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

    let formatted = {
        let dt: DateTime<Utc> = now.into();
        match format_str {
            Some(fmt) => dt.format(fmt).to_string(),
            None => dt.format("%a %b %e %H:%M:%S UTC %Y").to_string(),
        }
    };
    let _ = utc;

    (0, format!("{formatted}\n"), String::new())
}

fn cmd_help() -> (i32, String, String) {
    let msg = format!(
        "VibeArbor Shell\n\
         Built-ins: {}\n\
         Delegated tools: {}\n",
        BUILTIN_CMDS.join(", "),
        EXTERNAL_DELEGATED_CMDS.join(", ")
    );
    (0, msg, String::new())
}

fn cmd_docker_stub(cmd: &str) -> (i32, String, String) {
    let msg = format!(
        "{cmd}: unavailable on iPadOS — Docker containers and local VMs are not supported.\n\
         Use one of these supported alternatives instead:\n\
         - Local embedded database: bun:sqlite or PGlite\n\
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
        let path = match sandbox.resolve_path(cwd, &raw) {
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
