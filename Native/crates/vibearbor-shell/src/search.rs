//! Pure-Rust implementations of `grep`, `rg`, and `find`.

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};

use crate::gitignore::{self, GlobFilter};
use crate::regex_engine::{glob_match, is_word_char, RegexPattern};
use crate::sandbox::SandboxPolicy;

fn is_probably_binary(bytes: &[u8]) -> bool {
    let check_len = bytes.len().min(8192);
    bytes[..check_len].contains(&0)
}

#[derive(Clone, Copy)]
struct SearchDisplayOpts {
    line_numbers: bool,
    invert: bool,
    files_with_matches: bool,
    count_only: bool,
    only_matching: bool,
    quiet: bool,
    whole_word: bool,
    fixed_strings: bool,
    before_context: usize,
    after_context: usize,
    max_count: Option<usize>,
}

fn compile_patterns(
    patterns: &[String],
    ignore_case: bool,
    fixed_strings: bool,
    whole_word: bool,
) -> Result<Vec<RegexPattern>, String> {
    let mut compiled = Vec::with_capacity(patterns.len());
    for pat in patterns {
        let effective = if !fixed_strings && whole_word {
            format!("\\b(?:{pat})\\b")
        } else {
            pat.clone()
        };
        compiled.push(RegexPattern::compile(
            &effective,
            ignore_case,
            fixed_strings,
        )?);
    }
    Ok(compiled)
}

fn matching_ranges(
    line: &str,
    regexes: &[RegexPattern],
    fixed_strings: bool,
    whole_word: bool,
) -> Vec<(usize, usize)> {
    let mut ranges = Vec::new();
    for re in regexes {
        for (s, e) in re.find_all_matches(line) {
            if fixed_strings && whole_word {
                let left_ok = s == 0
                    || !line[..s]
                        .chars()
                        .next_back()
                        .is_some_and(is_word_char);
                let right_ok = e == line.len()
                    || !line[e..].chars().next().is_some_and(is_word_char);
                if !(left_ok && right_ok) {
                    continue;
                }
            }
            ranges.push((s, e));
        }
    }
    if ranges.len() > 1 {
        ranges.sort_by_key(|&(s, e)| (s, e));
        let mut deduped: Vec<(usize, usize)> = Vec::with_capacity(ranges.len());
        for (s, e) in ranges {
            if let Some(last) = deduped.last_mut() {
                if s < last.1 {
                    if e > last.1 {
                        last.1 = e;
                    }
                    continue;
                }
                if s == last.0 && e == last.1 {
                    continue;
                }
            }
            deduped.push((s, e));
        }
        deduped
    } else {
        ranges
    }
}

fn line_is_match(
    line: &str,
    regexes: &[RegexPattern],
    fixed_strings: bool,
    whole_word: bool,
) -> bool {
    if fixed_strings && whole_word {
        !matching_ranges(line, regexes, true, true).is_empty()
    } else {
        regexes.iter().any(|re| re.is_match(line))
    }
}

fn format_line_prefix(
    label: Option<&str>,
    line_no: Option<usize>,
    sep: char,
    line: &str,
) -> String {
    match (label, line_no) {
        (Some(lbl), Some(n)) => format!("{lbl}{sep}{n}{sep}{line}\n"),
        (Some(lbl), None) => format!("{lbl}{sep}{line}\n"),
        (None, Some(n)) => format!("{n}{sep}{line}\n"),
        (None, None) => format!("{line}\n"),
    }
}

fn search_text_target(
    text: &str,
    label: Option<&str>,
    stdin_l_label: &str,
    regexes: &[RegexPattern],
    opts: SearchDisplayOpts,
    out: &mut String,
    printed_any_hunk: &mut bool,
    interrupt_flag: &AtomicBool,
) -> Result<bool, ()> {
    let lines: Vec<&str> = text.lines().collect();
    let mut is_match = vec![false; lines.len()];
    let mut match_count = 0usize;
    let mut matched = false;

    for (idx, line) in lines.iter().enumerate() {
        if interrupt_flag.load(Ordering::SeqCst) {
            return Err(());
        }
        if opts.max_count.is_some_and(|m| match_count >= m) {
            break;
        }
        let hit = line_is_match(line, regexes, opts.fixed_strings, opts.whole_word) ^ opts.invert;
        if hit {
            matched = true;
            match_count += 1;
            is_match[idx] = true;
            if opts.quiet {
                return Ok(true);
            }
            if opts.files_with_matches {
                out.push_str(label.unwrap_or(stdin_l_label));
                out.push('\n');
                return Ok(true);
            }
        }
    }

    if !matched {
        if opts.count_only && !opts.quiet && !opts.files_with_matches {
            if let Some(lbl) = label {
                out.push_str(&format!("{lbl}:0\n"));
            } else {
                out.push_str("0\n");
            }
        }
        return Ok(false);
    }

    if opts.count_only {
        if let Some(lbl) = label {
            out.push_str(&format!("{lbl}:{match_count}\n"));
        } else {
            out.push_str(&format!("{match_count}\n"));
        }
        return Ok(true);
    }

    if opts.only_matching {
        if opts.invert {
            return Ok(true);
        }
        for (idx, line) in lines.iter().enumerate() {
            if !is_match[idx] {
                continue;
            }
            let ranges = matching_ranges(line, regexes, opts.fixed_strings, opts.whole_word);
            for (s, e) in ranges {
                let piece = &line[s..e];
                if piece.is_empty() {
                    continue;
                }
                let lno = opts.line_numbers.then_some(idx + 1);
                out.push_str(&format_line_prefix(label, lno, ':', piece));
            }
        }
        return Ok(true);
    }

    let has_context = opts.before_context > 0 || opts.after_context > 0;
    if !has_context {
        for (idx, line) in lines.iter().enumerate() {
            if is_match[idx] {
                let lno = opts.line_numbers.then_some(idx + 1);
                out.push_str(&format_line_prefix(label, lno, ':', line));
            }
        }
        return Ok(true);
    }

    let mut is_print = vec![false; lines.len()];
    for (idx, &m) in is_match.iter().enumerate() {
        if m {
            let start = idx.saturating_sub(opts.before_context);
            let end = (idx + opts.after_context).min(lines.len().saturating_sub(1));
            for slot in &mut is_print[start..=end] {
                *slot = true;
            }
        }
    }

    let mut prev_printed: Option<usize> = None;
    for (idx, line) in lines.iter().enumerate() {
        if !is_print[idx] {
            continue;
        }
        if let Some(prev) = prev_printed {
            if idx > prev + 1 {
                out.push_str("--\n");
            }
        } else if *printed_any_hunk {
            out.push_str("--\n");
        }
        *printed_any_hunk = true;
        prev_printed = Some(idx);

        let sep = if is_match[idx] { ':' } else { '-' };
        let lno = opts.line_numbers.then_some(idx + 1);
        out.push_str(&format_line_prefix(label, lno, sep, line));
    }

    Ok(true)
}

fn parse_usize_opt(val: &str, cmd: &str, flag: &str) -> Result<usize, String> {
    val.parse::<usize>()
        .map_err(|_| format!("{cmd}: invalid number '{val}' for {flag}\n"))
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
    let mut only_matching = false;
    let mut quiet = false;
    let mut whole_word = false;
    let mut filename_mode: Option<bool> = None;
    let mut before_context = 0usize;
    let mut after_context = 0usize;
    let mut max_count: Option<usize> = None;
    let mut patterns: Vec<String> = Vec::new();
    let mut has_pattern_spec = false;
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
        if !end_of_opts {
            if arg == "-e" || arg == "--regexp" {
                i += 1;
                if i >= args.len() {
                    return (
                        2,
                        String::new(),
                        "grep: option requires an argument -- e\n".to_string(),
                    );
                }
                patterns.push(args[i].clone());
                has_pattern_spec = true;
                i += 1;
                continue;
            }
            if let Some(p) = arg.strip_prefix("--regexp=") {
                patterns.push(p.to_string());
                has_pattern_spec = true;
                i += 1;
                continue;
            }
            if arg == "-f" || arg == "--file" {
                i += 1;
                if i >= args.len() {
                    return (
                        2,
                        String::new(),
                        "grep: option requires an argument -- f\n".to_string(),
                    );
                }
                match read_pattern_file(&args[i], cwd, sandbox) {
                    Ok(mut pats) => patterns.append(&mut pats),
                    Err(err) => return (2, String::new(), format!("grep: {err}\n")),
                }
                has_pattern_spec = true;
                i += 1;
                continue;
            }
            if let Some(f) = arg.strip_prefix("--file=") {
                match read_pattern_file(f, cwd, sandbox) {
                    Ok(mut pats) => patterns.append(&mut pats),
                    Err(err) => return (2, String::new(), format!("grep: {err}\n")),
                }
                has_pattern_spec = true;
                i += 1;
                continue;
            }
            if arg == "-A" || arg == "--after-context" {
                i += 1;
                if i >= args.len() {
                    return (
                        2,
                        String::new(),
                        "grep: option requires an argument -- A\n".to_string(),
                    );
                }
                match parse_usize_opt(&args[i], "grep", "-A") {
                    Ok(n) => after_context = n,
                    Err(e) => return (2, String::new(), e),
                }
                i += 1;
                continue;
            }
            if let Some(v) = arg.strip_prefix("--after-context=") {
                match parse_usize_opt(v, "grep", "--after-context") {
                    Ok(n) => after_context = n,
                    Err(e) => return (2, String::new(), e),
                }
                i += 1;
                continue;
            }
            if let Some(v) = arg.strip_prefix("-A") {
                if !v.is_empty() && v.chars().all(|c| c.is_ascii_digit()) {
                    match parse_usize_opt(v, "grep", "-A") {
                        Ok(n) => after_context = n,
                        Err(e) => return (2, String::new(), e),
                    }
                    i += 1;
                    continue;
                }
            }
            if arg == "-B" || arg == "--before-context" {
                i += 1;
                if i >= args.len() {
                    return (
                        2,
                        String::new(),
                        "grep: option requires an argument -- B\n".to_string(),
                    );
                }
                match parse_usize_opt(&args[i], "grep", "-B") {
                    Ok(n) => before_context = n,
                    Err(e) => return (2, String::new(), e),
                }
                i += 1;
                continue;
            }
            if let Some(v) = arg.strip_prefix("--before-context=") {
                match parse_usize_opt(v, "grep", "--before-context") {
                    Ok(n) => before_context = n,
                    Err(e) => return (2, String::new(), e),
                }
                i += 1;
                continue;
            }
            if let Some(v) = arg.strip_prefix("-B") {
                if !v.is_empty() && v.chars().all(|c| c.is_ascii_digit()) {
                    match parse_usize_opt(v, "grep", "-B") {
                        Ok(n) => before_context = n,
                        Err(e) => return (2, String::new(), e),
                    }
                    i += 1;
                    continue;
                }
            }
            if arg == "-C" || arg == "--context" {
                i += 1;
                if i >= args.len() {
                    return (
                        2,
                        String::new(),
                        "grep: option requires an argument -- C\n".to_string(),
                    );
                }
                match parse_usize_opt(&args[i], "grep", "-C") {
                    Ok(n) => {
                        before_context = n;
                        after_context = n;
                    }
                    Err(e) => return (2, String::new(), e),
                }
                i += 1;
                continue;
            }
            if let Some(v) = arg.strip_prefix("--context=") {
                match parse_usize_opt(v, "grep", "--context") {
                    Ok(n) => {
                        before_context = n;
                        after_context = n;
                    }
                    Err(e) => return (2, String::new(), e),
                }
                i += 1;
                continue;
            }
            if let Some(v) = arg.strip_prefix("-C") {
                if !v.is_empty() && v.chars().all(|c| c.is_ascii_digit()) {
                    match parse_usize_opt(v, "grep", "-C") {
                        Ok(n) => {
                            before_context = n;
                            after_context = n;
                        }
                        Err(e) => return (2, String::new(), e),
                    }
                    i += 1;
                    continue;
                }
            }
            if arg == "-m" || arg == "--max-count" {
                i += 1;
                if i >= args.len() {
                    return (
                        2,
                        String::new(),
                        "grep: option requires an argument -- m\n".to_string(),
                    );
                }
                match parse_usize_opt(&args[i], "grep", "-m") {
                    Ok(n) => max_count = Some(n),
                    Err(e) => return (2, String::new(), e),
                }
                i += 1;
                continue;
            }
            if let Some(v) = arg.strip_prefix("--max-count=") {
                match parse_usize_opt(v, "grep", "--max-count") {
                    Ok(n) => max_count = Some(n),
                    Err(e) => return (2, String::new(), e),
                }
                i += 1;
                continue;
            }
            if let Some(v) = arg.strip_prefix("-m") {
                if !v.is_empty() && v.chars().all(|c| c.is_ascii_digit()) {
                    match parse_usize_opt(v, "grep", "-m") {
                        Ok(n) => max_count = Some(n),
                        Err(e) => return (2, String::new(), e),
                    }
                    i += 1;
                    continue;
                }
            }
            match arg.as_str() {
                "--only-matching" => {
                    only_matching = true;
                    i += 1;
                    continue;
                }
                "--quiet" | "--silent" => {
                    quiet = true;
                    i += 1;
                    continue;
                }
                "--word-regexp" => {
                    whole_word = true;
                    i += 1;
                    continue;
                }
                "--with-filename" => {
                    filename_mode = Some(true);
                    i += 1;
                    continue;
                }
                "--no-filename" => {
                    filename_mode = Some(false);
                    i += 1;
                    continue;
                }
                "--ignore-case" => {
                    ignore_case = true;
                    i += 1;
                    continue;
                }
                "--line-number" => {
                    line_numbers = true;
                    i += 1;
                    continue;
                }
                "--invert-match" => {
                    invert = true;
                    i += 1;
                    continue;
                }
                "--fixed-strings" => {
                    fixed_strings = true;
                    i += 1;
                    continue;
                }
                "--files-with-matches" => {
                    files_with_matches = true;
                    i += 1;
                    continue;
                }
                "--count" => {
                    count_only = true;
                    i += 1;
                    continue;
                }
                "--recursive" => {
                    recursive = true;
                    i += 1;
                    continue;
                }
                _ => {}
            }
            if arg.starts_with('-') && arg.len() > 1 {
                let mut chars = arg[1..].chars();
                while let Some(ch) = chars.next() {
                    match ch {
                        'i' => ignore_case = true,
                        'n' => line_numbers = true,
                        'r' | 'R' => recursive = true,
                        'v' => invert = true,
                        'l' => files_with_matches = true,
                        'F' => fixed_strings = true,
                        'E' => {}
                        'c' => count_only = true,
                        'o' => only_matching = true,
                        'q' => quiet = true,
                        'w' => whole_word = true,
                        'H' => filename_mode = Some(true),
                        'h' => filename_mode = Some(false),
                        'e' => {
                            let rest = chars.as_str();
                            if !rest.is_empty() {
                                patterns.push(rest.to_string());
                            } else {
                                i += 1;
                                if i >= args.len() {
                                    return (
                                        2,
                                        String::new(),
                                        "grep: option requires an argument -- e\n".to_string(),
                                    );
                                }
                                patterns.push(args[i].clone());
                            }
                            has_pattern_spec = true;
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
                                        2,
                                        String::new(),
                                        "grep: option requires an argument -- f\n".to_string(),
                                    );
                                }
                                args[i].clone()
                            };
                            match read_pattern_file(&file_arg, cwd, sandbox) {
                                Ok(mut pats) => patterns.append(&mut pats),
                                Err(err) => return (2, String::new(), format!("grep: {err}\n")),
                            }
                            has_pattern_spec = true;
                            break;
                        }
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
        }
        if !has_pattern_spec {
            patterns.push(arg.clone());
            has_pattern_spec = true;
        } else {
            paths.push(arg.clone());
        }
        i += 1;
    }

    if !has_pattern_spec {
        return (2, String::new(), "grep: missing pattern\n".to_string());
    }
    let regexes = match compile_patterns(&patterns, ignore_case, fixed_strings, whole_word) {
        Ok(r) => r,
        Err(err) => return (2, String::new(), format!("grep: invalid pattern: {err}\n")),
    };

    let display_opts = SearchDisplayOpts {
        line_numbers,
        invert,
        files_with_matches,
        count_only,
        only_matching,
        quiet,
        whole_word,
        fixed_strings,
        before_context,
        after_context,
        max_count,
    };

    let mut out = String::new();
    let mut err_out = String::new();
    let mut matched_any = false;
    let mut printed_any_hunk = false;

    if paths.is_empty() {
        let lbl = if filename_mode == Some(true) {
            Some("(standard input)")
        } else {
            None
        };
        match search_text_target(
            stdin,
            lbl,
            "(standard input)",
            &regexes,
            display_opts,
            &mut out,
            &mut printed_any_hunk,
            interrupt_flag,
        ) {
            Ok(matched) => return (if matched { 0 } else { 1 }, out, err_out),
            Err(()) => return (130, out, "Interrupted\n".to_string()),
        }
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

    let show_filename = filename_mode.unwrap_or(file_targets.len() > 1 || recursive);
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

        let target_label = show_filename.then_some(label.as_str());
        match search_text_target(
            &text,
            target_label,
            &label,
            &regexes,
            display_opts,
            &mut out,
            &mut printed_any_hunk,
            interrupt_flag,
        ) {
            Ok(matched) => {
                if matched {
                    matched_any = true;
                    if quiet {
                        return (0, String::new(), String::new());
                    }
                }
            }
            Err(()) => return (130, out, "Interrupted\n".to_string()),
        }
    }

    let code = if !err_out.is_empty() {
        2
    } else if matched_any {
        0
    } else {
        1
    };
    (code, out, err_out)
}

fn read_pattern_file(raw: &str, cwd: &Path, sandbox: &SandboxPolicy) -> Result<Vec<String>, String> {
    let path = sandbox.resolve_path(cwd, raw)?;
    if path.is_dir() {
        return Err(format!("{raw}: Is a directory"));
    }
    let content = fs::read_to_string(&path).map_err(|e| format!("{raw}: {e}"))?;
    Ok(content
        .lines()
        .map(|l| l.trim_end_matches('\r').to_string())
        .collect())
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
    let mut only_matching = false;
    let mut quiet = false;
    let mut count_only = false;
    let mut whole_word = false;
    let mut before_context = 0usize;
    let mut after_context = 0usize;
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
        if !end_of_opts {
            if arg == "--files" {
                list_files_only = true;
                i += 1;
                continue;
            }
            if arg == "-g" || arg == "--glob" {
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
            if let Some(g) = arg.strip_prefix("--glob=") {
                globs.push(GlobFilter::parse(g));
                i += 1;
                continue;
            }
            if arg == "-A" || arg == "--after-context" {
                i += 1;
                if i >= args.len() {
                    return (
                        2,
                        String::new(),
                        "rg: --after-context requires an argument\n".to_string(),
                    );
                }
                match parse_usize_opt(&args[i], "rg", "-A") {
                    Ok(n) => after_context = n,
                    Err(e) => return (2, String::new(), e),
                }
                i += 1;
                continue;
            }
            if let Some(v) = arg.strip_prefix("--after-context=") {
                match parse_usize_opt(v, "rg", "--after-context") {
                    Ok(n) => after_context = n,
                    Err(e) => return (2, String::new(), e),
                }
                i += 1;
                continue;
            }
            if let Some(v) = arg.strip_prefix("-A") {
                if !v.is_empty() && v.chars().all(|c| c.is_ascii_digit()) {
                    match parse_usize_opt(v, "rg", "-A") {
                        Ok(n) => after_context = n,
                        Err(e) => return (2, String::new(), e),
                    }
                    i += 1;
                    continue;
                }
            }
            if arg == "-B" || arg == "--before-context" {
                i += 1;
                if i >= args.len() {
                    return (
                        2,
                        String::new(),
                        "rg: --before-context requires an argument\n".to_string(),
                    );
                }
                match parse_usize_opt(&args[i], "rg", "-B") {
                    Ok(n) => before_context = n,
                    Err(e) => return (2, String::new(), e),
                }
                i += 1;
                continue;
            }
            if let Some(v) = arg.strip_prefix("--before-context=") {
                match parse_usize_opt(v, "rg", "--before-context") {
                    Ok(n) => before_context = n,
                    Err(e) => return (2, String::new(), e),
                }
                i += 1;
                continue;
            }
            if let Some(v) = arg.strip_prefix("-B") {
                if !v.is_empty() && v.chars().all(|c| c.is_ascii_digit()) {
                    match parse_usize_opt(v, "rg", "-B") {
                        Ok(n) => before_context = n,
                        Err(e) => return (2, String::new(), e),
                    }
                    i += 1;
                    continue;
                }
            }
            if arg == "-C" || arg == "--context" {
                i += 1;
                if i >= args.len() {
                    return (
                        2,
                        String::new(),
                        "rg: --context requires an argument\n".to_string(),
                    );
                }
                match parse_usize_opt(&args[i], "rg", "-C") {
                    Ok(n) => {
                        before_context = n;
                        after_context = n;
                    }
                    Err(e) => return (2, String::new(), e),
                }
                i += 1;
                continue;
            }
            if let Some(v) = arg.strip_prefix("--context=") {
                match parse_usize_opt(v, "rg", "--context") {
                    Ok(n) => {
                        before_context = n;
                        after_context = n;
                    }
                    Err(e) => return (2, String::new(), e),
                }
                i += 1;
                continue;
            }
            if let Some(v) = arg.strip_prefix("-C") {
                if !v.is_empty() && v.chars().all(|c| c.is_ascii_digit()) {
                    match parse_usize_opt(v, "rg", "-C") {
                        Ok(n) => {
                            before_context = n;
                            after_context = n;
                        }
                        Err(e) => return (2, String::new(), e),
                    }
                    i += 1;
                    continue;
                }
            }
            match arg.as_str() {
                "--no-line-number" => {
                    line_numbers = false;
                    i += 1;
                    continue;
                }
                "--ignore-case" => {
                    ignore_case = true;
                    i += 1;
                    continue;
                }
                "--fixed-strings" => {
                    fixed_strings = true;
                    i += 1;
                    continue;
                }
                "--files-with-matches" => {
                    files_with_matches = true;
                    i += 1;
                    continue;
                }
                "--only-matching" => {
                    only_matching = true;
                    i += 1;
                    continue;
                }
                "--quiet" | "--silent" => {
                    quiet = true;
                    i += 1;
                    continue;
                }
                "--count" => {
                    count_only = true;
                    i += 1;
                    continue;
                }
                "--word-regexp" => {
                    whole_word = true;
                    i += 1;
                    continue;
                }
                _ => {}
            }
            if arg.starts_with('-') && arg.len() > 1 {
                for ch in arg[1..].chars() {
                    match ch {
                        'i' => ignore_case = true,
                        'n' => line_numbers = true,
                        'N' => line_numbers = false,
                        'l' => files_with_matches = true,
                        'F' => fixed_strings = true,
                        'v' => invert = true,
                        'o' => only_matching = true,
                        'q' => quiet = true,
                        'c' => count_only = true,
                        'w' => whole_word = true,
                        _ => return (2, String::new(), format!("rg: unknown flag '-{ch}'\n")),
                    }
                }
                i += 1;
                continue;
            }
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
    let regexes = match compile_patterns(
        std::slice::from_ref(pat_str),
        ignore_case,
        fixed_strings,
        whole_word,
    ) {
        Ok(r) => r,
        Err(err) => return (2, String::new(), format!("rg: invalid regex: {err}\n")),
    };

    let display_opts = SearchDisplayOpts {
        line_numbers,
        invert,
        files_with_matches,
        count_only,
        only_matching,
        quiet,
        whole_word,
        fixed_strings,
        before_context,
        after_context,
        max_count: None,
    };

    // If stdin was piped and no explicit path was passed, search stdin (like ripgrep).
    if positional.len() == 1 && !stdin.is_empty() {
        let mut out = String::new();
        let mut printed_any_hunk = false;
        match search_text_target(
            stdin,
            None,
            "<stdin>",
            &regexes,
            display_opts,
            &mut out,
            &mut printed_any_hunk,
            interrupt_flag,
        ) {
            Ok(matched) => return (if matched { 0 } else { 1 }, out, String::new()),
            Err(()) => return (130, out, "Interrupted\n".to_string()),
        }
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
    let mut printed_any_hunk = false;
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
        let label = show_file_prefix.then_some(display.as_str());
        // For `rg -c`, skip files with 0 matches (standard ripgrep behavior).
        let mut file_out = String::new();
        match search_text_target(
            &text,
            label,
            &display,
            &regexes,
            display_opts,
            &mut file_out,
            &mut printed_any_hunk,
            interrupt_flag,
        ) {
            Ok(matched) => {
                if matched {
                    matched_any = true;
                    if quiet {
                        return (0, String::new(), String::new());
                    }
                    out.push_str(&file_out);
                } else if !count_only {
                    out.push_str(&file_out);
                }
            }
            Err(()) => return (130, out, "Interrupted\n".to_string()),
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
