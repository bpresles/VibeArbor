//! Pure-Rust `sed` stream editor with BRE/ERE support, capture groups, addresses, and sandbox-safe `-i`.

use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};

use crate::output::{
    floor_char_boundary, read_file_bounded, ReadBoundedError, MAX_OUTPUT_BYTES,
    MAX_READ_FILE_BYTES,
};
use crate::regex_engine::RegexPattern;
use crate::sandbox::SandboxPolicy;

#[derive(Clone)]
enum Address {
    Line(usize),
    LastLine,
    Regex(RegexPattern),
}

#[derive(Clone)]
enum AddressSpec {
    All,
    One(Address),
    Range(Address, Address),
}

#[derive(Clone)]
enum SedCmdKind {
    Subst {
        regex: Option<RegexPattern>,
        repl: String,
        global: bool,
        print: bool,
        nth: Option<usize>,
        case_insensitive: bool,
    },
    Print,
    Delete,
    Quit,
    LineNumber,
    Translit(HashMap<char, char>),
    Append(String),
    Insert(String),
    Change(String),
    Group(Vec<SedCommand>),
}

#[derive(Clone)]
struct SedCommand {
    addr: AddressSpec,
    negated: bool,
    kind: SedCmdKind,
    range_active: bool,
}

pub fn run_sed(
    args: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
) -> (i32, String, String) {
    let mut quiet = false;
    let mut extended = false;
    let mut in_place_ext: Option<String> = None;
    let mut scripts: Vec<String> = Vec::new();
    let mut has_script_flag = false;
    let mut positional: Vec<String> = Vec::new();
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
            if arg == "--quiet" || arg == "--silent" {
                quiet = true;
                i += 1;
                continue;
            }
            if arg == "--regexp-extended" {
                extended = true;
                i += 1;
                continue;
            }
            if arg == "--in-place" {
                in_place_ext = Some(String::new());
                i += 1;
                continue;
            }
            if let Some(ext) = arg.strip_prefix("--in-place=") {
                in_place_ext = Some(ext.to_string());
                i += 1;
                continue;
            }
            if arg == "-e" || arg == "--expression" {
                i += 1;
                if i >= args.len() {
                    return (
                        1,
                        String::new(),
                        "sed: option requires an argument -- e\n".to_string(),
                    );
                }
                scripts.push(args[i].clone());
                has_script_flag = true;
                i += 1;
                continue;
            }
            if let Some(expr) = arg.strip_prefix("--expression=") {
                scripts.push(expr.to_string());
                has_script_flag = true;
                i += 1;
                continue;
            }
            if arg == "-f" || arg == "--file" {
                i += 1;
                if i >= args.len() {
                    return (
                        1,
                        String::new(),
                        "sed: option requires an argument -- f\n".to_string(),
                    );
                }
                match read_sed_script_file(&args[i], cwd, sandbox) {
                    Ok(s) => scripts.push(s),
                    Err(err) => return (1, String::new(), format!("sed: {err}\n")),
                }
                has_script_flag = true;
                i += 1;
                continue;
            }
            if let Some(f) = arg.strip_prefix("--file=") {
                match read_sed_script_file(f, cwd, sandbox) {
                    Ok(s) => scripts.push(s),
                    Err(err) => return (1, String::new(), format!("sed: {err}\n")),
                }
                has_script_flag = true;
                i += 1;
                continue;
            }
            if arg == "-i" {
                in_place_ext = Some(String::new());
                i += 1;
                continue;
            }
            if let Some(ext) = arg.strip_prefix("-i") {
                in_place_ext = Some(ext.to_string());
                i += 1;
                continue;
            }
            if arg.starts_with('-') && arg.len() > 1 {
                let mut chars = arg[1..].chars();
                while let Some(ch) = chars.next() {
                    match ch {
                        'n' => quiet = true,
                        'E' | 'r' => extended = true,
                        'e' => {
                            let rest = chars.as_str();
                            if !rest.is_empty() {
                                scripts.push(rest.to_string());
                            } else {
                                i += 1;
                                if i >= args.len() {
                                    return (
                                        1,
                                        String::new(),
                                        "sed: option requires an argument -- e\n".to_string(),
                                    );
                                }
                                scripts.push(args[i].clone());
                            }
                            has_script_flag = true;
                            break;
                        }
                        'f' => {
                            let rest = chars.as_str();
                            let file_arg = if !rest.is_empty() {
                                rest.to_string()
                            } else {
                                i += 1;
                                if i >= args.len() {
                                    return (
                                        1,
                                        String::new(),
                                        "sed: option requires an argument -- f\n".to_string(),
                                    );
                                }
                                args[i].clone()
                            };
                            match read_sed_script_file(&file_arg, cwd, sandbox) {
                                Ok(s) => scripts.push(s),
                                Err(err) => return (1, String::new(), format!("sed: {err}\n")),
                            }
                            has_script_flag = true;
                            break;
                        }
                        'i' => {
                            in_place_ext = Some(chars.as_str().to_string());
                            break;
                        }
                        _ => {
                            return (
                                1,
                                String::new(),
                                format!("sed: invalid option -- '{ch}'\n"),
                            )
                        }
                    }
                }
                i += 1;
                continue;
            }
        }
        positional.push(arg.clone());
        i += 1;
    }

    let files = if has_script_flag {
        positional
    } else if let Some((first, rest)) = positional.split_first() {
        scripts.push(first.clone());
        rest.to_vec()
    } else {
        return (1, String::new(), "sed: missing script\n".to_string());
    };

    let full_script = scripts.join("\n");
    let cmds = match parse_sed_script(&full_script, extended) {
        Ok(c) => c,
        Err(err) => return (1, String::new(), format!("sed: {err}\n")),
    };

    if let Some(ref ext) = in_place_ext {
        if files.is_empty() || files.iter().any(|f| f == "-") {
            return (
                1,
                String::new(),
                "sed: -i may not be used with stdin\n".to_string(),
            );
        }
        for raw in &files {
            let path = match resolve_inplace_target(raw, cwd, sandbox) {
                Ok(p) => p,
                Err(err) => return (1, String::new(), format!("sed: {err}\n")),
            };
            let content = match read_file_bounded(&path, MAX_READ_FILE_BYTES) {
                Ok(bytes) => String::from_utf8_lossy(&bytes).into_owned(),
                Err(ReadBoundedError::IsDirectory) => {
                    return (1, String::new(), format!("sed: {raw}: Is a directory\n"));
                }
                Err(ReadBoundedError::TooLarge(_)) => {
                    return (
                        1,
                        String::new(),
                        format!(
                            "sed: {raw}: input exceeds maximum size ({MAX_READ_FILE_BYTES} bytes)\n"
                        ),
                    );
                }
                Err(ReadBoundedError::Io(err)) => {
                    return (1, String::new(), format!("sed: {raw}: {err}\n"));
                }
            };
            let mut file_cmds = cmds.clone();
            let result = match run_sed_on_text(
                &content,
                &mut file_cmds,
                quiet,
                MAX_READ_FILE_BYTES as usize,
                interrupt_flag,
            ) {
                Ok((out, false)) => out,
                Ok((_, true)) => {
                    return (
                        1,
                        String::new(),
                        format!(
                            "sed: {raw}: output exceeds maximum size ({MAX_READ_FILE_BYTES} bytes)\n"
                        ),
                    );
                }
                Err(()) => return (130, String::new(), "Interrupted\n".to_string()),
            };
            if !ext.is_empty() {
                let backup_raw = format!("{raw}{ext}");
                let backup_path = match sandbox.resolve_write_path(cwd, &backup_raw) {
                    Ok(p) => p,
                    Err(err) => return (1, String::new(), format!("sed: {err}\n")),
                };
                if let Err(err) = fs::write(&backup_path, content.as_bytes()) {
                    return (
                        1,
                        String::new(),
                        format!("sed: {backup_raw}: {err}\n"),
                    );
                }
            }
            if let Err(err) = write_atomic_in_place(&path, result.as_bytes()) {
                return (1, String::new(), format!("sed: {raw}: {err}\n"));
            }
        }
        return (0, String::new(), String::new());
    }

    let combined_input = if files.is_empty() {
        if stdin.len() as u64 > MAX_READ_FILE_BYTES {
            return (
                1,
                String::new(),
                format!("sed: stdin exceeds maximum size ({MAX_READ_FILE_BYTES} bytes)\n"),
            );
        }
        stdin.to_string()
    } else {
        let mut buf = String::new();
        for raw in &files {
            if raw == "-" {
                if buf.len().saturating_add(stdin.len()) as u64 > MAX_READ_FILE_BYTES {
                    return (
                        1,
                        String::new(),
                        format!("sed: input exceeds maximum size ({MAX_READ_FILE_BYTES} bytes)\n"),
                    );
                }
                buf.push_str(stdin);
                continue;
            }
            let path = match sandbox.resolve_path(cwd, raw) {
                Ok(p) => p,
                Err(err) => return (1, String::new(), format!("sed: {err}\n")),
            };
            match read_file_bounded(&path, MAX_READ_FILE_BYTES) {
                Ok(bytes) => {
                    let s = String::from_utf8_lossy(&bytes);
                    if buf.len().saturating_add(s.len()) as u64 > MAX_READ_FILE_BYTES {
                        return (
                            1,
                            String::new(),
                            format!(
                                "sed: input exceeds maximum size ({MAX_READ_FILE_BYTES} bytes)\n"
                            ),
                        );
                    }
                    buf.push_str(&s);
                }
                Err(ReadBoundedError::IsDirectory) => {
                    return (1, String::new(), format!("sed: {raw}: Is a directory\n"));
                }
                Err(ReadBoundedError::TooLarge(_)) => {
                    return (
                        1,
                        String::new(),
                        format!(
                            "sed: {raw}: input exceeds maximum size ({MAX_READ_FILE_BYTES} bytes)\n"
                        ),
                    );
                }
                Err(ReadBoundedError::Io(err)) => {
                    return (1, String::new(), format!("sed: {raw}: {err}\n"));
                }
            }
        }
        buf
    };

    let mut run_cmds = cmds;
    match run_sed_on_text(&combined_input, &mut run_cmds, quiet, MAX_OUTPUT_BYTES, interrupt_flag) {
        Ok((out, false)) => (0, out, String::new()),
        Ok((out, true)) => (
            1,
            out,
            format!("sed: output truncated at {MAX_OUTPUT_BYTES} bytes\n"),
        ),
        Err(()) => (130, String::new(), "Interrupted\n".to_string()),
    }
}

fn resolve_inplace_target(raw: &str, cwd: &Path, sandbox: &SandboxPolicy) -> Result<PathBuf, String> {
    let raw_path = Path::new(raw);
    if let Some(file_name) = raw_path.file_name() {
        let parent_str = raw_path
            .parent()
            .and_then(|p| {
                if p.as_os_str().is_empty() {
                    Some(".")
                } else {
                    p.to_str()
                }
            })
            .unwrap_or(".");
        let parent_resolved = sandbox.resolve_path(cwd, parent_str)?;
        let direct = parent_resolved.join(file_name);
        if sandbox.is_protected_db_path(&direct) {
            return Err(format!(
                "Access denied: protected internal database directory: {raw}"
            ));
        }
        if sandbox.is_protected_git_hooks_path(&direct) {
            return Err("Access denied: writing to .git/hooks is prohibited".to_string());
        }
        if sandbox.is_protected_git_path(&direct) {
            return Err(
                "Access denied: direct writes to .git are prohibited (use git subcommands)"
                    .to_string(),
            );
        }
        if let Ok(meta) = fs::symlink_metadata(&direct) {
            if meta.file_type().is_symlink() {
                return Err(format!("{raw}: refusing to edit symbolic link in-place"));
            }
        }
    }
    sandbox.resolve_write_path(cwd, raw)
}

fn write_atomic_in_place(path: &Path, content: &[u8]) -> Result<(), std::io::Error> {
    static TEMP_SEQ: AtomicU64 = AtomicU64::new(0);
    let parent = path.parent().unwrap_or_else(|| Path::new("."));
    let base = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("sed");
    let pid = std::process::id();
    let orig_perms = fs::metadata(path).ok().map(|m| m.permissions());

    let mut tmp_path = None;
    let mut file = None;
    for _ in 0..32 {
        let seq = TEMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let candidate = parent.join(format!(".{base}.sedtmp.{pid}.{seq}"));
        match fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&candidate)
        {
            Ok(f) => {
                tmp_path = Some(candidate);
                file = Some(f);
                break;
            }
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(e),
        }
    }

    let (Some(tmp), Some(mut f)) = (tmp_path, file) else {
        return Err(std::io::Error::new(
            std::io::ErrorKind::AlreadyExists,
            "could not create temporary file",
        ));
    };

    let write_res = (|| -> Result<(), std::io::Error> {
        use std::io::Write;
        f.write_all(content)?;
        f.flush()?;
        drop(f);
        if let Some(perms) = orig_perms {
            let _ = fs::set_permissions(&tmp, perms);
        }
        fs::rename(&tmp, path)?;
        Ok(())
    })();

    if write_res.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    write_res
}

fn read_sed_script_file(raw: &str, cwd: &Path, sandbox: &SandboxPolicy) -> Result<String, String> {
    let path = sandbox.resolve_path(cwd, raw)?;
    match read_file_bounded(&path, MAX_READ_FILE_BYTES) {
        Ok(bytes) => Ok(String::from_utf8_lossy(&bytes).into_owned()),
        Err(ReadBoundedError::IsDirectory) => Err(format!("{raw}: Is a directory")),
        Err(ReadBoundedError::TooLarge(_)) => Err(format!(
            "{raw}: script file exceeds maximum size ({MAX_READ_FILE_BYTES} bytes)"
        )),
        Err(ReadBoundedError::Io(e)) => Err(format!("{raw}: {e}")),
    }
}

fn run_sed_on_text(
    input: &str,
    cmds: &mut [SedCommand],
    quiet: bool,
    max_out_bytes: usize,
    interrupt_flag: &AtomicBool,
) -> Result<(String, bool), ()> {
    if input.is_empty() {
        return Ok((String::new(), false));
    }
    let lines: Vec<&str> = input.lines().collect();
    let total = lines.len();
    let mut out = String::new();
    let mut last_regex: Option<RegexPattern> = None;

    for (idx, line) in lines.iter().enumerate() {
        if interrupt_flag.load(Ordering::SeqCst) {
            return Err(());
        }
        let line_no = idx + 1;
        let is_last = line_no == total;
        let mut pat_space = (*line).to_string();
        let mut appends: Vec<String> = Vec::new();
        let mut deleted = false;
        let mut quit_after = false;

        exec_sed_commands(
            cmds,
            line_no,
            is_last,
            &mut pat_space,
            &mut appends,
            &mut out,
            &mut deleted,
            &mut quit_after,
            &mut last_regex,
        );

        if !deleted && !quiet {
            out.push_str(&pat_space);
            out.push('\n');
        }
        for app in appends {
            out.push_str(&app);
            out.push('\n');
        }
        if out.len() > max_out_bytes {
            let cut = floor_char_boundary(&out, max_out_bytes);
            out.truncate(cut);
            return Ok((out, true));
        }
        if quit_after {
            break;
        }
    }

    Ok((out, false))
}

#[allow(clippy::too_many_arguments)]
fn exec_sed_commands(
    cmds: &mut [SedCommand],
    line_no: usize,
    is_last: bool,
    pat_space: &mut String,
    appends: &mut Vec<String>,
    out: &mut String,
    deleted: &mut bool,
    quit_after: &mut bool,
    last_regex: &mut Option<RegexPattern>,
) {
    for cmd in cmds {
        if *deleted || *quit_after {
            break;
        }
        let matched = match_address(&mut cmd.addr, &mut cmd.range_active, cmd.negated, line_no, is_last, pat_space);
        if !matched {
            continue;
        }
        match &mut cmd.kind {
            SedCmdKind::Subst {
                regex,
                repl,
                global,
                print,
                nth,
                case_insensitive,
            } => {
                let active_regex = match regex.as_ref() {
                    Some(r) => {
                        *last_regex = Some(r.clone());
                        r
                    }
                    None => match last_regex.as_ref() {
                        Some(r) => r,
                        None => continue,
                    },
                };
                let _ = case_insensitive;
                let (new_text, count) = apply_subst(pat_space, active_regex, repl, *global, *nth);
                if count > 0 {
                    *pat_space = new_text;
                    if *print {
                        out.push_str(pat_space);
                        out.push('\n');
                    }
                }
            }
            SedCmdKind::Print => {
                out.push_str(pat_space);
                out.push('\n');
            }
            SedCmdKind::Delete => {
                *deleted = true;
                break;
            }
            SedCmdKind::Quit => {
                *quit_after = true;
                break;
            }
            SedCmdKind::LineNumber => {
                out.push_str(&format!("{line_no}\n"));
            }
            SedCmdKind::Translit(map) => {
                let mapped: String = pat_space
                    .chars()
                    .map(|c| map.get(&c).copied().unwrap_or(c))
                    .collect();
                *pat_space = mapped;
            }
            SedCmdKind::Append(text) => {
                appends.push(text.clone());
            }
            SedCmdKind::Insert(text) => {
                out.push_str(text);
                out.push('\n');
            }
            SedCmdKind::Change(text) => {
                let end_of_range = match &cmd.addr {
                    AddressSpec::Range(_, _) => !cmd.range_active,
                    _ => true,
                };
                if end_of_range {
                    out.push_str(text);
                    out.push('\n');
                }
                *deleted = true;
                break;
            }
            SedCmdKind::Group(sub_cmds) => {
                exec_sed_commands(
                    sub_cmds,
                    line_no,
                    is_last,
                    pat_space,
                    appends,
                    out,
                    deleted,
                    quit_after,
                    last_regex,
                );
            }
        }
    }
}

fn eval_single_addr(addr: &Address, line_no: usize, is_last: bool, pat_space: &str) -> bool {
    match addr {
        Address::Line(n) => line_no == *n,
        Address::LastLine => is_last,
        Address::Regex(re) => re.is_match(pat_space),
    }
}

fn match_address(
    spec: &mut AddressSpec,
    range_active: &mut bool,
    negated: bool,
    line_no: usize,
    is_last: bool,
    pat_space: &str,
) -> bool {
    let raw_hit = match spec {
        AddressSpec::All => true,
        AddressSpec::One(addr) => eval_single_addr(addr, line_no, is_last, pat_space),
        AddressSpec::Range(a1, a2) => {
            if !*range_active {
                if eval_single_addr(a1, line_no, is_last, pat_space) {
                    let closes_immediately = match a2 {
                        Address::Line(n) => line_no >= *n,
                        Address::LastLine => is_last,
                        Address::Regex(_) => false,
                    };
                    if !closes_immediately {
                        *range_active = true;
                    }
                    true
                } else {
                    false
                }
            } else {
                let close = match a2 {
                    Address::Line(n) => line_no >= *n,
                    Address::LastLine => is_last,
                    Address::Regex(re) => re.is_match(pat_space),
                };
                if close {
                    *range_active = false;
                }
                true
            }
        }
    };
    raw_hit ^ negated
}

fn apply_subst(
    text: &str,
    regex: &RegexPattern,
    repl: &str,
    global: bool,
    nth: Option<usize>,
) -> (String, usize) {
    let mut out = String::with_capacity(text.len());
    let mut pos = 0usize;
    let mut match_idx = 0usize;
    let mut replaced = 0usize;

    while pos <= text.len() {
        let Some(caps) = regex.find_captures_from(text, pos) else {
            break;
        };
        let Some((s, e)) = caps[0] else {
            break;
        };
        match_idx += 1;
        let should_replace = if global {
            nth.is_none_or(|n| match_idx >= n)
        } else {
            match_idx == nth.unwrap_or(1)
        };

        if should_replace {
            out.push_str(&text[pos..s]);
            out.push_str(&expand_repl(repl, text, &caps));
            replaced += 1;
            if !global && nth.is_none_or(|n| match_idx >= n) {
                out.push_str(&text[e..]);
                return (out, replaced);
            }
        } else {
            out.push_str(&text[pos..e]);
        }

        if e > s {
            pos = e;
        } else {
            if e >= text.len() {
                break;
            }
            let ch = text[e..].chars().next().unwrap();
            if !should_replace {
                out.push(ch);
            } else {
                out.push(ch);
            }
            pos = e + ch.len_utf8();
        }
    }

    if replaced == 0 {
        return (text.to_string(), 0);
    }
    out.push_str(&text[pos..]);
    (out, replaced)
}

fn expand_repl(repl: &str, text: &str, caps: &[Option<(usize, usize)>]) -> String {
    let mut out = String::with_capacity(repl.len());
    let mut chars = repl.chars();
    while let Some(ch) = chars.next() {
        if ch == '&' {
            if let Some((s, e)) = caps.first().copied().flatten() {
                out.push_str(&text[s..e]);
            }
            continue;
        }
        if ch == '\\' {
            let Some(next) = chars.next() else {
                out.push('\\');
                break;
            };
            match next {
                '&' => out.push('&'),
                '\\' => out.push('\\'),
                'n' => out.push('\n'),
                't' => out.push('\t'),
                '0'..='9' => {
                    let idx = (next as u8 - b'0') as usize;
                    if let Some((s, e)) = caps.get(idx).copied().flatten() {
                        out.push_str(&text[s..e]);
                    }
                }
                other => out.push(other),
            }
            continue;
        }
        out.push(ch);
    }
    out
}

pub fn bre_to_ere(pat: &str) -> String {
    let chars: Vec<char> = pat.chars().collect();
    let mut out = String::with_capacity(pat.len());
    let mut i = 0;

    while i < chars.len() {
        let ch = chars[i];
        if ch == '[' {
            out.push('[');
            i += 1;
            if i < chars.len() && chars[i] == '^' {
                out.push('^');
                i += 1;
            }
            let mut first = true;
            while i < chars.len() {
                let c = chars[i];
                if c == '[' && i + 1 < chars.len() && chars[i + 1] == ':' {
                    out.push('[');
                    out.push(':');
                    i += 2;
                    while i < chars.len() {
                        if chars[i] == ':' && i + 1 < chars.len() && chars[i + 1] == ']' {
                            out.push(':');
                            out.push(']');
                            i += 2;
                            break;
                        }
                        out.push(chars[i]);
                        i += 1;
                    }
                    first = false;
                    continue;
                }
                out.push(c);
                i += 1;
                if c == '\\' && i < chars.len() {
                    out.push(chars[i]);
                    i += 1;
                } else if c == ']' && !first {
                    break;
                }
                first = false;
            }
            continue;
        }
        if ch == '\\' {
            if i + 1 < chars.len() {
                let next = chars[i + 1];
                if matches!(next, '(' | ')' | '+' | '?' | '|' | '{' | '}') {
                    out.push(next);
                } else {
                    out.push('\\');
                    out.push(next);
                }
                i += 2;
            } else {
                out.push('\\');
                i += 1;
            }
            continue;
        }
        if matches!(ch, '(' | ')' | '+' | '?' | '|' | '{' | '}') {
            out.push('\\');
            out.push(ch);
        } else {
            out.push(ch);
        }
        i += 1;
    }

    out
}

fn repl_has_backref(repl: &str) -> bool {
    let mut chars = repl.chars();
    while let Some(ch) = chars.next() {
        if ch == '\\' {
            if let Some(next) = chars.next() {
                if ('1'..='9').contains(&next) {
                    return true;
                }
            }
        }
    }
    false
}

fn ere_needs_capture_engine(ere: &str) -> bool {
    let chars: Vec<char> = ere.chars().collect();
    let mut i = 0usize;
    let mut in_class = false;
    let mut class_first = false;

    while i < chars.len() {
        let ch = chars[i];
        if in_class {
            if ch == '[' && i + 1 < chars.len() && chars[i + 1] == ':' {
                i += 2;
                while i < chars.len() {
                    if chars[i] == ':' && i + 1 < chars.len() && chars[i + 1] == ']' {
                        i += 2;
                        break;
                    }
                    i += 1;
                }
                class_first = false;
                continue;
            }
            if ch == '\\' {
                i += 2;
                class_first = false;
                continue;
            }
            if ch == ']' && !class_first {
                in_class = false;
            } else {
                class_first = false;
            }
            i += 1;
            continue;
        }
        if ch == '[' {
            in_class = true;
            i += 1;
            if i < chars.len() && chars[i] == '^' {
                i += 1;
            }
            class_first = true;
            continue;
        }
        if ch == '\\' {
            if i + 1 < chars.len() {
                let next = chars[i + 1];
                if ('1'..='9').contains(&next) {
                    return true;
                }
                i += 2;
                continue;
            }
            i += 1;
            continue;
        }
        if ch == '{' && i + 1 < chars.len() && chars[i + 1].is_ascii_digit() {
            return true;
        }
        if matches!(ch, '*' | '+' | '?') && i + 1 < chars.len() && chars[i + 1] == '?' {
            return true;
        }
        i += 1;
    }
    false
}

fn compile_sed_regex(
    raw: &str,
    extended: bool,
    case_insensitive: bool,
    repl_needs_captures: bool,
) -> Result<RegexPattern, String> {
    let ere = if extended {
        raw.to_string()
    } else {
        bre_to_ere(raw)
    };
    if repl_needs_captures || ere_needs_capture_engine(&ere) {
        RegexPattern::compile_with_captures(&ere, case_insensitive)
    } else {
        RegexPattern::compile(&ere, case_insensitive, false)
    }
}

struct SedParser<'a> {
    src: &'a str,
    pos: usize,
    extended: bool,
}

impl<'a> SedParser<'a> {
    fn peek_byte(&self) -> Option<u8> {
        self.src.as_bytes().get(self.pos).copied()
    }

    fn peek_char(&self) -> Option<char> {
        self.src[self.pos..].chars().next()
    }

    fn next_char(&mut self) -> Option<char> {
        let ch = self.peek_char()?;
        self.pos += ch.len_utf8();
        Some(ch)
    }

    fn skip_ws_and_seps(&mut self) {
        while let Some(b) = self.peek_byte() {
            if matches!(b, b' ' | b'\t' | b'\r' | b'\n' | b';') {
                self.pos += 1;
            } else if b == b'#' {
                while self.pos < self.src.len() && self.src.as_bytes()[self.pos] != b'\n' {
                    self.pos += 1;
                }
            } else {
                break;
            }
        }
    }

    fn skip_hws(&mut self) {
        while let Some(b) = self.peek_byte() {
            if matches!(b, b' ' | b'\t') {
                self.pos += 1;
            } else {
                break;
            }
        }
    }

    fn parse_block(&mut self, stop_on_rbrace: bool) -> Result<Vec<SedCommand>, String> {
        let mut cmds = Vec::new();
        loop {
            self.skip_ws_and_seps();
            if self.pos >= self.src.len() {
                if stop_on_rbrace {
                    return Err("unclosed '{' in script".to_string());
                }
                break;
            }
            if stop_on_rbrace && self.peek_byte() == Some(b'}') {
                self.pos += 1;
                break;
            }
            cmds.push(self.parse_command()?);
        }
        Ok(cmds)
    }

    fn parse_addr(&mut self) -> Result<Option<Address>, String> {
        self.skip_hws();
        let Some(b) = self.peek_byte() else {
            return Ok(None);
        };
        if b.is_ascii_digit() {
            let start = self.pos;
            while self.peek_byte().is_some_and(|c| c.is_ascii_digit()) {
                self.pos += 1;
            }
            let n = self.src[start..self.pos]
                .parse::<usize>()
                .map_err(|_| "invalid line number".to_string())?;
            return Ok(Some(Address::Line(n)));
        }
        if b == b'$' {
            self.pos += 1;
            return Ok(Some(Address::LastLine));
        }
        if b == b'/' {
            self.pos += 1;
            let pat = self.read_delimited('/', false)?;
            let re = compile_sed_regex(&pat, self.extended, false, false)?;
            return Ok(Some(Address::Regex(re)));
        }
        if b == b'\\' {
            self.pos += 1;
            let delim = self
                .next_char()
                .ok_or_else(|| "trailing '\\' in address".to_string())?;
            let pat = self.read_delimited(delim, false)?;
            let re = compile_sed_regex(&pat, self.extended, false, false)?;
            return Ok(Some(Address::Regex(re)));
        }
        Ok(None)
    }

    fn read_delimited(&mut self, delim: char, unescape_delim_only: bool) -> Result<String, String> {
        let mut out = String::new();
        while let Some(ch) = self.next_char() {
            if ch == delim {
                return Ok(out);
            }
            if ch == '\n' {
                return Err(format!("unterminated delimiter '{delim}'"));
            }
            if ch == '\\' {
                let Some(next) = self.next_char() else {
                    return Err(format!("unterminated delimiter '{delim}'"));
                };
                if next == delim {
                    out.push(delim);
                } else if unescape_delim_only {
                    out.push('\\');
                    out.push(next);
                } else if next == 'n' {
                    out.push('\n');
                } else {
                    out.push('\\');
                    out.push(next);
                }
                continue;
            }
            out.push(ch);
        }
        Err(format!("unterminated delimiter '{delim}'"))
    }

    fn read_text_arg(&mut self) -> String {
        self.skip_hws();
        if self.peek_byte() == Some(b'\\') {
            self.pos += 1;
            if self.peek_byte() == Some(b'\n') {
                self.pos += 1;
            }
        }
        let mut out = String::new();
        while let Some(ch) = self.next_char() {
            if ch == '\n' {
                break;
            }
            if ch == '\\' && self.peek_byte() == Some(b'\n') {
                self.pos += 1;
                out.push('\n');
                continue;
            }
            out.push(ch);
        }
        out
    }

    fn parse_command(&mut self) -> Result<SedCommand, String> {
        let addr = match self.parse_addr()? {
            None => AddressSpec::All,
            Some(a1) => {
                self.skip_hws();
                if self.peek_byte() == Some(b',') {
                    self.pos += 1;
                    let a2 = self
                        .parse_addr()?
                        .ok_or_else(|| "expected second address after ','".to_string())?;
                    AddressSpec::Range(a1, a2)
                } else {
                    AddressSpec::One(a1)
                }
            }
        };

        self.skip_hws();
        let negated = if self.peek_byte() == Some(b'!') {
            self.pos += 1;
            self.skip_hws();
            true
        } else {
            false
        };

        let cmd_ch = self
            .next_char()
            .ok_or_else(|| "missing command in script".to_string())?;
        let kind = match cmd_ch {
            '{' => {
                let inner = self.parse_block(true)?;
                SedCmdKind::Group(inner)
            }
            'p' => SedCmdKind::Print,
            'd' => SedCmdKind::Delete,
            'q' => SedCmdKind::Quit,
            '=' => SedCmdKind::LineNumber,
            'a' => SedCmdKind::Append(self.read_text_arg()),
            'i' => SedCmdKind::Insert(self.read_text_arg()),
            'c' => SedCmdKind::Change(self.read_text_arg()),
            's' => {
                let delim = self
                    .next_char()
                    .filter(|&c| c != '\n')
                    .ok_or_else(|| "missing delimiter after 's'".to_string())?;
                let pat = self.read_delimited(delim, true)?;
                let repl = self.read_delimited(delim, true)?;
                let mut global = false;
                let mut print = false;
                let mut case_insensitive = false;
                let mut nth: Option<usize> = None;
                let mut digits = String::new();
                while let Some(ch) = self.peek_char() {
                    match ch {
                        'g' => {
                            global = true;
                            self.next_char();
                        }
                        'p' => {
                            print = true;
                            self.next_char();
                        }
                        'i' | 'I' => {
                            case_insensitive = true;
                            self.next_char();
                        }
                        d if d.is_ascii_digit() => {
                            digits.push(d);
                            self.next_char();
                        }
                        ' ' | '\t' | '\r' | '\n' | ';' | '}' => break,
                        other => return Err(format!("unknown option to 's': '{other}'")),
                    }
                }
                if !digits.is_empty() {
                    let n = digits
                        .parse::<usize>()
                        .map_err(|_| "invalid occurrence count in 's'".to_string())?;
                    if n == 0 {
                        return Err("number option to 's' may not be zero".to_string());
                    }
                    nth = Some(n);
                }
                let regex = if pat.is_empty() {
                    None
                } else {
                    Some(compile_sed_regex(
                        &pat,
                        self.extended,
                        case_insensitive,
                        repl_has_backref(&repl),
                    )?)
                };
                SedCmdKind::Subst {
                    regex,
                    repl,
                    global,
                    print,
                    nth,
                    case_insensitive,
                }
            }
            'y' => {
                let delim = self
                    .next_char()
                    .filter(|&c| c != '\n')
                    .ok_or_else(|| "missing delimiter after 'y'".to_string())?;
                let src = self.read_delimited(delim, false)?;
                let dst = self.read_delimited(delim, false)?;
                let src_chars: Vec<char> = unescape_translit(&src);
                let dst_chars: Vec<char> = unescape_translit(&dst);
                if src_chars.len() != dst_chars.len() {
                    return Err("'y' strings must have the same length".to_string());
                }
                let mut map = HashMap::new();
                for (s, d) in src_chars.into_iter().zip(dst_chars.into_iter()) {
                    map.insert(s, d);
                }
                SedCmdKind::Translit(map)
            }
            other => return Err(format!("unknown command '{other}'")),
        };

        Ok(SedCommand {
            addr,
            negated,
            kind,
            range_active: false,
        })
    }
}

fn unescape_translit(s: &str) -> Vec<char> {
    let mut out = Vec::new();
    let mut chars = s.chars();
    while let Some(c) = chars.next() {
        if c == '\\' {
            match chars.next() {
                Some('n') => out.push('\n'),
                Some('t') => out.push('\t'),
                Some('\\') => out.push('\\'),
                Some(other) => out.push(other),
                None => out.push('\\'),
            }
        } else {
            out.push(c);
        }
    }
    out
}

fn parse_sed_script(script: &str, extended: bool) -> Result<Vec<SedCommand>, String> {
    let mut parser = SedParser {
        src: script,
        pos: 0,
        extended,
    };
    parser.parse_block(false)
}
