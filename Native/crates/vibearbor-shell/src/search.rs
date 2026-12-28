//! Pure-Rust implementations of `grep`, `rg`, and `find`.

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};

use crate::gitignore::{self, GlobFilter};
use crate::regex_engine::{glob_match, RegexPattern};
use crate::sandbox::SandboxPolicy;

fn is_probably_binary(bytes: &[u8]) -> bool {
    let check_len = bytes.len().min(8192);
    bytes[..check_len].contains(&0)
}

pub fn run_grep(
    args: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
) -> (i32, String, String) {
    let mut ignore_case = false;
    let mut line_numbers = false;
    let mut recursive = false;
    let mut invert = false;
    let mut files_with_matches = false;
    let mut fixed_strings = false;
    let mut count_only = false;
    let mut pattern_arg: Option<String> = None;
    let mut paths: Vec<String> = Vec::new();
    let mut end_of_opts = false;

    let mut i = 0;
    while i < args.len() {
        let arg = &args[i];
        if !end_of_opts && arg == "--" {
            end_of_opts = true;
            i += 1;
            continue;
        }
        if !end_of_opts && (arg == "-e" || arg == "--regexp") {
            i += 1;
            if i >= args.len() {
                return (
                    2,
                    String::new(),
                    "grep: option requires an argument -- e\n".to_string(),
                );
            }
            pattern_arg = Some(args[i].clone());
            i += 1;
            continue;
        }
        if !end_of_opts && arg.starts_with('-') && arg.len() > 1 {
            for ch in arg[1..].chars() {
                match ch {
                    'i' => ignore_case = true,
                    'n' => line_numbers = true,
                    'r' | 'R' => recursive = true,
                    'v' => invert = true,
                    'l' => files_with_matches = true,
                    'F' => fixed_strings = true,
                    'E' => {}
                    'c' => count_only = true,
                    _ => {
                        return (
                            2,
                            String::new(),
                            format!("grep: invalid option -- '{ch}'\n"),
                        )
                    }
                }
            }
            i += 1;
            continue;
        }
        if pattern_arg.is_none() {
            pattern_arg = Some(arg.clone());
        } else {
            paths.push(arg.clone());
        }
        i += 1;
    }

    let Some(pat_str) = pattern_arg else {
        return (2, String::new(), "grep: missing pattern\n".to_string());
    };
    let regex = match RegexPattern::compile(&pat_str, ignore_case, fixed_strings) {
        Ok(r) => r,
        Err(err) => return (2, String::new(), format!("grep: invalid pattern: {err}\n")),
    };

    let mut out = String::new();
    let mut err_out = String::new();
    let mut matched_any = false;

    if paths.is_empty() {
        let mut match_count = 0usize;
        for (idx, line) in stdin.lines().enumerate() {
            if interrupt_flag.load(Ordering::SeqCst) {
                return (130, out, "Interrupted\n".to_string());
            }
            let hit = regex.is_match(line) ^ invert;
            if hit {
                matched_any = true;
                match_count += 1;
                if files_with_matches {
                    out.push_str("(standard input)\n");
                    break;
                }
                if !count_only {
                    if line_numbers {
                        out.push_str(&format!("{}:{line}\n", idx + 1));
                    } else {
                        out.push_str(line);
                        out.push('\n');
                    }
                }
            }
        }
        if count_only && !files_with_matches {
            out.push_str(&format!("{match_count}\n"));
        }
        return (if matched_any { 0 } else { 1 }, out, err_out);
    }

    let mut file_targets: Vec<(PathBuf, String)> = Vec::new();
    for raw in &paths {
        if raw == "-" {
            file_targets.push((PathBuf::new(), "-".to_string()));
            continue;
        }
        let resolved = match sandbox.resolve_path(cwd, raw) {
            Ok(p) => p,
            Err(err) => {
                err_out.push_str(&format!("grep: {err}\n"));
                continue;
            }
        };
        if resolved.is_dir() {
            if !recursive {
                err_out.push_str(&format!("grep: {raw}: Is a directory\n"));
                continue;
            }
            collect_files_recursive(
                &resolved,
                Path::new(raw),
                sandbox,
                interrupt_flag,
                &mut file_targets,
            );
        } else {
            file_targets.push((resolved, raw.clone()));
        }
    }

    let show_filename = file_targets.len() > 1 || recursive;
    for (path, label) in file_targets {
        if interrupt_flag.load(Ordering::SeqCst) {
            return (130, out, "Interrupted\n".to_string());
        }
        let text = if label == "-" {
            stdin.to_string()
        } else {
            match fs::read(&path) {
                Ok(bytes) => {
                    if is_probably_binary(&bytes) {
                        continue;
                    }
                    String::from_utf8_lossy(&bytes).into_owned()
                }
                Err(err) => {
                    err_out.push_str(&format!("grep: {label}: {err}\n"));
                    continue;
                }
            }
        };

        let mut match_count = 0usize;
        for (idx, line) in text.lines().enumerate() {
            let hit = regex.is_match(line) ^ invert;
            if hit {
                matched_any = true;
                match_count += 1;
                if files_with_matches {
                    out.push_str(&format!("{label}\n"));
                    break;
                }
                if !count_only {
                    if show_filename && line_numbers {
                        out.push_str(&format!("{label}:{}:{line}\n", idx + 1));
                    } else if show_filename {
                        out.push_str(&format!("{label}:{line}\n"));
                    } else if line_numbers {
                        out.push_str(&format!("{}:{line}\n", idx + 1));
                    } else {
                        out.push_str(line);
                        out.push('\n');
                    }
                }
            }
        }
        if count_only && !files_with_matches {
            if show_filename {
                out.push_str(&format!("{label}:{match_count}\n"));
            } else {
                out.push_str(&format!("{match_count}\n"));
            }
        }
    }

    let code = if !err_out.is_empty() && !matched_any {
        2
    } else if matched_any {
        0
    } else {
        1
    };
    (code, out, err_out)
}

fn collect_files_recursive(
    dir: &Path,
    display: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
    out: &mut Vec<(PathBuf, String)>,
) {
    if interrupt_flag.load(Ordering::SeqCst)
        || !dir.starts_with(&sandbox.root)
        || sandbox.is_protected_db_path(dir)
    {
        return;
    }
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    let mut sorted: Vec<_> = entries.filter_map(Result::ok).collect();
    sorted.sort_by_key(|e| e.file_name());
    for entry in sorted {
        let Ok(ft) = entry.file_type() else {
            continue;
        };
        if ft.is_symlink() {
            continue;
        }
        let path = entry.path();
        if !path.starts_with(&sandbox.root) || sandbox.is_protected_db_path(&path) {
            continue;
        }
        let disp = display.join(entry.file_name());
        if ft.is_dir() {
            collect_files_recursive(&path, &disp, sandbox, interrupt_flag, out);
        } else if ft.is_file() {
            out.push((path, disp.to_string_lossy().into_owned()));
        }
    }
}

pub fn run_rg(
    args: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
) -> (i32, String, String) {
    let mut ignore_case = false;
    let mut line_numbers = true;
    let mut files_with_matches = false;
    let mut list_files_only = false;
    let mut fixed_strings = false;
    let mut invert = false;
    let mut globs: Vec<GlobFilter> = Vec::new();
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
        if !end_of_opts && arg == "--files" {
            list_files_only = true;
            i += 1;
            continue;
        }
        if !end_of_opts && (arg == "-g" || arg == "--glob") {
            i += 1;
            if i >= args.len() {
                return (
                    2,
                    String::new(),
                    "rg: --glob requires an argument\n".to_string(),
                );
            }
            globs.push(GlobFilter::parse(&args[i]));
            i += 1;
            continue;
        }
        if !end_of_opts {
            if let Some(g) = arg.strip_prefix("--glob=") {
                globs.push(GlobFilter::parse(g));
                i += 1;
                continue;
            }
        }
        if !end_of_opts && arg == "--no-line-number" {
            line_numbers = false;
            i += 1;
            continue;
        }
        if !end_of_opts && arg == "--ignore-case" {
            ignore_case = true;
            i += 1;
            continue;
        }
        if !end_of_opts && arg == "--fixed-strings" {
            fixed_strings = true;
            i += 1;
            continue;
        }
        if !end_of_opts && arg == "--files-with-matches" {
            files_with_matches = true;
            i += 1;
            continue;
        }
        if !end_of_opts && arg.starts_with('-') && arg.len() > 1 {
            for ch in arg[1..].chars() {
                match ch {
                    'i' => ignore_case = true,
                    'n' => line_numbers = true,
                    'N' => line_numbers = false,
                    'l' => files_with_matches = true,
                    'F' => fixed_strings = true,
                    'v' => invert = true,
                    _ => return (2, String::new(), format!("rg: unknown flag '-{ch}'\n")),
                }
            }
            i += 1;
            continue;
        }
        positional.push(arg.clone());
        i += 1;
    }

    if list_files_only {
        let raw_roots: Vec<String> = if positional.is_empty() {
            vec![".".to_string()]
        } else {
            positional
        };
        let mut roots = Vec::with_capacity(raw_roots.len());
        for r in &raw_roots {
            match sandbox.resolve_path(cwd, r) {
                Ok(p) => roots.push(p),
                Err(err) => return (2, String::new(), format!("rg: {err}\n")),
            }
        }
        let display_roots: Vec<PathBuf> = raw_roots.iter().map(PathBuf::from).collect();
        let files =
            match gitignore::walk_files(&roots, &display_roots, &globs, sandbox, interrupt_flag) {
                Ok(f) => f,
                Err(_) => return (130, String::new(), "Interrupted\n".to_string()),
            };
        let mut out = String::new();
        for (_, disp) in &files {
            out.push_str(disp);
            out.push('\n');
        }
        return (if files.is_empty() { 1 } else { 0 }, out, String::new());
    }

    let Some(pat_str) = positional.first() else {
        return (2, String::new(), "rg: missing search pattern\n".to_string());
    };
    let regex = match RegexPattern::compile(pat_str, ignore_case, fixed_strings) {
        Ok(r) => r,
        Err(err) => return (2, String::new(), format!("rg: invalid regex: {err}\n")),
    };

    // If stdin was piped and no explicit path was passed, search stdin (like ripgrep).
    if positional.len() == 1 && !stdin.is_empty() {
        let mut out = String::new();
        let mut matched = false;
        for (idx, line) in stdin.lines().enumerate() {
            if regex.is_match(line) ^ invert {
                matched = true;
                if files_with_matches {
                    out.push_str("<stdin>\n");
                    break;
                }
                if line_numbers {
                    out.push_str(&format!("{}:{line}\n", idx + 1));
                } else {
                    out.push_str(line);
                    out.push('\n');
                }
            }
        }
        return (if matched { 0 } else { 1 }, out, String::new());
    }

    let raw_roots: Vec<String> = if positional.len() <= 1 {
        vec![".".to_string()]
    } else {
        positional[1..].to_vec()
    };
    let mut roots = Vec::with_capacity(raw_roots.len());
    for r in &raw_roots {
        match sandbox.resolve_path(cwd, r) {
            Ok(p) => roots.push(p),
            Err(err) => return (2, String::new(), format!("rg: {err}\n")),
        }
    }
    let display_roots: Vec<PathBuf> = raw_roots.iter().map(PathBuf::from).collect();

    let files = match gitignore::walk_files(&roots, &display_roots, &globs, sandbox, interrupt_flag)
    {
        Ok(f) => f,
        Err(_) => return (130, String::new(), "Interrupted\n".to_string()),
    };

    let mut out = String::new();
    let mut matched_any = false;
    let show_file_prefix = !(files.len() == 1 && roots.len() == 1 && roots[0].is_file());

    for (path, display) in files {
        if interrupt_flag.load(Ordering::SeqCst) {
            return (130, out, "Interrupted\n".to_string());
        }
        let Ok(bytes) = fs::read(&path) else {
            continue;
        };
        if is_probably_binary(&bytes) {
            continue;
        }
        let text = String::from_utf8_lossy(&bytes);
        for (idx, line) in text.lines().enumerate() {
            if regex.is_match(line) ^ invert {
                matched_any = true;
                if files_with_matches {
                    out.push_str(&format!("{display}\n"));
                    break;
                }
                if show_file_prefix && line_numbers {
                    out.push_str(&format!("{display}:{}:{line}\n", idx + 1));
                } else if show_file_prefix {
                    out.push_str(&format!("{display}:{line}\n"));
                } else if line_numbers {
                    out.push_str(&format!("{}:{line}\n", idx + 1));
                } else {
                    out.push_str(line);
                    out.push('\n');
                }
            }
        }
    }

    (if matched_any { 0 } else { 1 }, out, String::new())
}

pub fn run_find(
    args: &[String],
    cwd: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
) -> (i32, String, String) {
    let mut roots = Vec::new();
    let mut name_glob: Option<(String, bool)> = None;
    let mut type_filter: Option<char> = None;
    let mut maxdepth: Option<usize> = None;

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "-name" => {
                i += 1;
                if i >= args.len() {
                    return (
                        1,
                        String::new(),
                        "find: missing argument to `-name'\n".to_string(),
                    );
                }
                name_glob = Some((args[i].clone(), false));
            }
            "-iname" => {
                i += 1;
                if i >= args.len() {
                    return (
                        1,
                        String::new(),
                        "find: missing argument to `-iname'\n".to_string(),
                    );
                }
                name_glob = Some((args[i].clone(), true));
            }
            "-type" => {
                i += 1;
                if i >= args.len() {
                    return (
                        1,
                        String::new(),
                        "find: missing argument to `-type'\n".to_string(),
                    );
                }
                let t = args[i].chars().next().unwrap_or('\0');
                if t != 'f' && t != 'd' {
                    return (
                        1,
                        String::new(),
                        format!("find: unknown argument to -type: {}\n", args[i]),
                    );
                }
                type_filter = Some(t);
            }
            "-maxdepth" => {
                i += 1;
                if i >= args.len() {
                    return (
                        1,
                        String::new(),
                        "find: missing argument to `-maxdepth'\n".to_string(),
                    );
                }
                match args[i].parse::<usize>() {
                    Ok(d) => maxdepth = Some(d),
                    Err(_) => {
                        return (
                            1,
                            String::new(),
                            format!("find: invalid maxdepth '{}'\n", args[i]),
                        )
                    }
                }
            }
            other if !other.starts_with('-') => {
                roots.push(other.to_string());
            }
            other => {
                return (
                    1,
                    String::new(),
                    format!("find: unknown predicate `{other}'\n"),
                );
            }
        }
        i += 1;
    }

    if roots.is_empty() {
        roots.push(".".to_string());
    }

    let mut out = String::new();
    let mut err_out = String::new();
    let mut exit_code = 0;

    for raw in roots {
        let resolved = match sandbox.resolve_path(cwd, &raw) {
            Ok(p) => p,
            Err(err) => {
                err_out.push_str(&format!("find: {err}\n"));
                exit_code = 1;
                continue;
            }
        };
        if !resolved.exists() {
            err_out.push_str(&format!("find: '{raw}': No such file or directory\n"));
            exit_code = 1;
            continue;
        }
        if let Err(()) = find_walk(
            &resolved,
            Path::new(&raw),
            0,
            maxdepth,
            &name_glob,
            type_filter,
            sandbox,
            interrupt_flag,
            &mut out,
        ) {
            return (130, out, "Interrupted\n".to_string());
        }
    }

    (exit_code, out, err_out)
}

#[allow(clippy::too_many_arguments)]
fn find_walk(
    real_path: &Path,
    display_path: &Path,
    depth: usize,
    maxdepth: Option<usize>,
    name_glob: &Option<(String, bool)>,
    type_filter: Option<char>,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
    out: &mut String,
) -> Result<(), ()> {
    if interrupt_flag.load(Ordering::SeqCst) {
        return Err(());
    }
    if !real_path.starts_with(&sandbox.root) || sandbox.is_protected_db_path(real_path) {
        return Ok(());
    }

    let is_dir = real_path.is_dir();
    let is_file = real_path.is_file();

    let type_ok = match type_filter {
        Some('d') => is_dir,
        Some('f') => is_file,
        _ => true,
    };

    let name_ok = match name_glob {
        Some((pat, ci)) => {
            let fname = display_path
                .file_name()
                .map(|n| n.to_string_lossy().into_owned())
                .unwrap_or_else(|| display_path.to_string_lossy().into_owned());
            if *ci {
                glob_match(&pat.to_lowercase(), &fname.to_lowercase())
            } else {
                glob_match(pat, &fname)
            }
        }
        None => true,
    };

    if type_ok && name_ok {
        out.push_str(&display_path.to_string_lossy());
        out.push('\n');
    }

    if is_dir && maxdepth.is_none_or(|m| depth < m) {
        if let Ok(entries) = fs::read_dir(real_path) {
            let mut sorted: Vec<_> = entries.filter_map(Result::ok).collect();
            sorted.sort_by_key(|e| e.file_name());
            for entry in sorted {
                let Ok(ft) = entry.file_type() else {
                    continue;
                };
                if ft.is_symlink() {
                    continue;
                }
                let child_real = entry.path();
                if !child_real.starts_with(&sandbox.root)
                    || sandbox.is_protected_db_path(&child_real)
                {
                    continue;
                }
                let child_disp = display_path.join(entry.file_name());
                find_walk(
                    &child_real,
                    &child_disp,
                    depth + 1,
                    maxdepth,
                    name_glob,
                    type_filter,
                    sandbox,
                    interrupt_flag,
                    out,
                )?;
            }
        }
    }

    Ok(())
}
