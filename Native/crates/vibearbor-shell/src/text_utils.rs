//! Pure-Rust zero-dependency text processing utilities:
//! `nl`, `tac`, `rev`, `paste`, and `comm`.

use std::cmp::Ordering;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering as AtomicOrdering};

use crate::output::{
    floor_char_boundary, read_file_bounded, ReadBoundedError, MAX_OUTPUT_BYTES,
    MAX_READ_FILE_BYTES,
};
use crate::sandbox::SandboxPolicy;

const MAX_TEXT_INPUT_BYTES: usize = MAX_READ_FILE_BYTES as usize;
const MAX_NL_WIDTH: usize = 64;

fn append_bounded_text(
    out: &mut String,
    chunk: &str,
    prog: &str,
    err: &mut String,
) -> bool {
    if out.len() >= MAX_OUTPUT_BYTES {
        err.push_str(&format!(
            "{prog}: output truncated at {MAX_OUTPUT_BYTES} bytes\n"
        ));
        return false;
    }
    let avail = MAX_OUTPUT_BYTES - out.len();
    if chunk.len() <= avail {
        out.push_str(chunk);
        true
    } else {
        let cut = floor_char_boundary(chunk, avail);
        out.push_str(&chunk[..cut]);
        err.push_str(&format!(
            "{prog}: output truncated at {MAX_OUTPUT_BYTES} bytes\n"
        ));
        false
    }
}

fn read_bounded_text(
    prog: &str,
    raw: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
) -> Result<String, String> {
    let resolved = sandbox
        .resolve_path(cwd, raw)
        .map_err(|e| format!("{prog}: {e}\n"))?;
    match read_file_bounded(&resolved, MAX_READ_FILE_BYTES) {
        Ok(bytes) => Ok(String::from_utf8_lossy(&bytes).into_owned()),
        Err(ReadBoundedError::IsDirectory) => Err(format!("{prog}: {raw}: Is a directory\n")),
        Err(ReadBoundedError::TooLarge(_)) => Err(format!(
            "{prog}: {raw}: input exceeds maximum size ({MAX_TEXT_INPUT_BYTES} bytes)\n"
        )),
        Err(ReadBoundedError::Io(e)) => Err(format!("{prog}: {raw}: {e}\n")),
    }
}

fn split_lines_preserve(input: &str) -> Vec<&str> {
    if input.is_empty() {
        return Vec::new();
    }
    let trimmed = input.strip_suffix('\n').unwrap_or(input);
    trimmed
        .split('\n')
        .map(|l| l.strip_suffix('\r').unwrap_or(l))
        .collect()
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum NlBodyStyle {
    All,
    NonEmpty,
    None,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum NlNumFmt {
    Left,
    RightSpace,
    RightZero,
}

pub fn run_nl(
    args: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
) -> (i32, String, String) {
    let mut body_style = NlBodyStyle::NonEmpty;
    let mut num_fmt = NlNumFmt::RightSpace;
    let mut sep = "\t".to_string();
    let mut width: usize = 6;
    let mut start_num: i64 = 1;
    let mut incr: i64 = 1;
    let mut files = Vec::new();
    let mut end_of_opts = false;
    let mut i = 0usize;

    while i < args.len() {
        let arg = &args[i];
        if !end_of_opts && arg == "--" {
            end_of_opts = true;
            i += 1;
            continue;
        }
        if !end_of_opts && arg.starts_with('-') && arg.len() > 1 {
            let chars: Vec<char> = arg[1..].chars().collect();
            let take_val = |i: &mut usize| -> Option<String> {
                let rest: String = chars[1..].iter().collect();
                if !rest.is_empty() {
                    Some(rest)
                } else {
                    *i += 1;
                    args.get(*i).cloned()
                }
            };
            match chars[0] {
                'b' => {
                    let Some(val) = take_val(&mut i) else {
                        return (2, String::new(), "nl: option '-b' requires an argument\n".to_string());
                    };
                    body_style = match val.as_str() {
                        "a" => NlBodyStyle::All,
                        "t" => NlBodyStyle::NonEmpty,
                        "n" => NlBodyStyle::None,
                        _ => {
                            return (
                                2,
                                String::new(),
                                format!("nl: invalid body numbering style '{val}'\n"),
                            );
                        }
                    };
                }
                'n' => {
                    let Some(val) = take_val(&mut i) else {
                        return (2, String::new(), "nl: option '-n' requires an argument\n".to_string());
                    };
                    num_fmt = match val.as_str() {
                        "ln" => NlNumFmt::Left,
                        "rn" => NlNumFmt::RightSpace,
                        "rz" => NlNumFmt::RightZero,
                        _ => {
                            return (
                                2,
                                String::new(),
                                format!("nl: invalid line numbering format '{val}'\n"),
                            );
                        }
                    };
                }
                's' => {
                    let Some(val) = take_val(&mut i) else {
                        return (2, String::new(), "nl: option '-s' requires an argument\n".to_string());
                    };
                    sep = val;
                }
                'w' => {
                    let Some(val) = take_val(&mut i) else {
                        return (2, String::new(), "nl: option '-w' requires an argument\n".to_string());
                    };
                    match val.parse::<usize>() {
                        Ok(w) if (1..=MAX_NL_WIDTH).contains(&w) => width = w,
                        _ => {
                            return (
                                2,
                                String::new(),
                                format!("nl: invalid line number width '{val}' (must be 1..={MAX_NL_WIDTH})\n"),
                            );
                        }
                    }
                }
                'v' => {
                    let Some(val) = take_val(&mut i) else {
                        return (2, String::new(), "nl: option '-v' requires an argument\n".to_string());
                    };
                    match val.parse::<i64>() {
                        Ok(v) => start_num = v,
                        Err(_) => {
                            return (
                                2,
                                String::new(),
                                format!("nl: invalid starting line number '{val}'\n"),
                            );
                        }
                    }
                }
                'i' => {
                    let Some(val) = take_val(&mut i) else {
                        return (2, String::new(), "nl: option '-i' requires an argument\n".to_string());
                    };
                    match val.parse::<i64>() {
                        Ok(v) => incr = v,
                        Err(_) => {
                            return (
                                2,
                                String::new(),
                                format!("nl: invalid line number increment '{val}'\n"),
                            );
                        }
                    }
                }
                other => {
                    return (2, String::new(), format!("nl: unknown option '-{other}'\n"));
                }
            }
            i += 1;
            continue;
        }
        files.push(arg.clone());
        i += 1;
    }

    if files.is_empty() {
        files.push("-".to_string());
    }

    let mut out = String::new();
    let mut err = String::new();
    let mut exit_code = 0;
    let mut line_num = start_num;

    for raw in &files {
        if interrupt_flag.load(AtomicOrdering::SeqCst) {
            return (130, out, "Interrupted\n".to_string());
        }
        let content = if raw == "-" {
            if stdin.len() > MAX_TEXT_INPUT_BYTES {
                return (
                    1,
                    out,
                    format!("nl: stdin exceeds maximum size ({MAX_TEXT_INPUT_BYTES} bytes)\n"),
                );
            }
            stdin.to_string()
        } else {
            match read_bounded_text("nl", raw, cwd, sandbox) {
                Ok(c) => c,
                Err(e) => {
                    err.push_str(&e);
                    exit_code = 1;
                    continue;
                }
            }
        };

        for line in split_lines_preserve(&content) {
            if interrupt_flag.load(AtomicOrdering::SeqCst) {
                return (130, out, "Interrupted\n".to_string());
            }
            let should_number = match body_style {
                NlBodyStyle::All => true,
                NlBodyStyle::NonEmpty => !line.is_empty(),
                NlBodyStyle::None => false,
            };
            let formatted = if should_number {
                let num_str = format_nl_number(line_num, width, num_fmt);
                line_num = line_num.saturating_add(incr);
                format!("{num_str}{sep}{line}\n")
            } else {
                format!("{:width$}{sep}{line}\n", "")
            };
            if !append_bounded_text(&mut out, &formatted, "nl", &mut err) {
                return (1, out, err);
            }
        }
    }

    (exit_code, out, err)
}

fn format_nl_number(n: i64, width: usize, fmt: NlNumFmt) -> String {
    match fmt {
        NlNumFmt::Left => format!("{n:<width$}"),
        NlNumFmt::RightSpace => format!("{n:>width$}"),
        NlNumFmt::RightZero => {
            if n < 0 {
                let abs = n.unsigned_abs().to_string();
                let zeros = width.saturating_sub(1 + abs.len());
                format!("-{}{abs}", "0".repeat(zeros))
            } else {
                format!("{n:0>width$}")
            }
        }
    }
}

pub fn run_tac(
    args: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
) -> (i32, String, String) {
    let mut files = Vec::new();
    let mut end_of_opts = false;
    for arg in args {
        if !end_of_opts && arg == "--" {
            end_of_opts = true;
            continue;
        }
        if !end_of_opts && arg.starts_with('-') && arg.len() > 1 {
            return (2, String::new(), format!("tac: unknown option '{arg}'\n"));
        }
        files.push(arg.clone());
    }
    if files.is_empty() {
        files.push("-".to_string());
    }

    let mut out = String::new();
    let mut err = String::new();
    let mut exit_code = 0;

    for raw in &files {
        if interrupt_flag.load(AtomicOrdering::SeqCst) {
            return (130, out, "Interrupted\n".to_string());
        }
        let content = if raw == "-" {
            if stdin.len() > MAX_TEXT_INPUT_BYTES {
                return (
                    1,
                    out,
                    format!("tac: stdin exceeds maximum size ({MAX_TEXT_INPUT_BYTES} bytes)\n"),
                );
            }
            stdin.to_string()
        } else {
            match read_bounded_text("tac", raw, cwd, sandbox) {
                Ok(c) => c,
                Err(e) => {
                    err.push_str(&e);
                    exit_code = 1;
                    continue;
                }
            }
        };

        let lines = split_lines_preserve(&content);
        for line in lines.into_iter().rev() {
            if interrupt_flag.load(AtomicOrdering::SeqCst) {
                return (130, out, "Interrupted\n".to_string());
            }
            if !append_bounded_text(&mut out, line, "tac", &mut err)
                || !append_bounded_text(&mut out, "\n", "tac", &mut err)
            {
                return (1, out, err);
            }
        }
    }

    (exit_code, out, err)
}

pub fn run_rev(
    args: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
) -> (i32, String, String) {
    let mut files = Vec::new();
    let mut end_of_opts = false;
    for arg in args {
        if !end_of_opts && arg == "--" {
            end_of_opts = true;
            continue;
        }
        if !end_of_opts && arg.starts_with('-') && arg.len() > 1 {
            return (2, String::new(), format!("rev: unknown option '{arg}'\n"));
        }
        files.push(arg.clone());
    }
    if files.is_empty() {
        files.push("-".to_string());
    }

    let mut out = String::new();
    let mut err = String::new();
    let mut exit_code = 0;

    for raw in &files {
        if interrupt_flag.load(AtomicOrdering::SeqCst) {
            return (130, out, "Interrupted\n".to_string());
        }
        let content = if raw == "-" {
            if stdin.len() > MAX_TEXT_INPUT_BYTES {
                return (
                    1,
                    out,
                    format!("rev: stdin exceeds maximum size ({MAX_TEXT_INPUT_BYTES} bytes)\n"),
                );
            }
            stdin.to_string()
        } else {
            match read_bounded_text("rev", raw, cwd, sandbox) {
                Ok(c) => c,
                Err(e) => {
                    err.push_str(&e);
                    exit_code = 1;
                    continue;
                }
            }
        };

        for line in split_lines_preserve(&content) {
            if interrupt_flag.load(AtomicOrdering::SeqCst) {
                return (130, out, "Interrupted\n".to_string());
            }
            let mut rev_line: String = line.chars().rev().collect();
            rev_line.push('\n');
            if !append_bounded_text(&mut out, &rev_line, "rev", &mut err) {
                return (1, out, err);
            }
        }
    }

    (exit_code, out, err)
}

fn parse_paste_delims(raw: &str) -> Vec<Option<char>> {
    let chars: Vec<char> = raw.chars().collect();
    let mut out = Vec::new();
    let mut i = 0usize;
    while i < chars.len() {
        if chars[i] == '\\' && i + 1 < chars.len() {
            let esc = chars[i + 1];
            i += 2;
            match esc {
                'n' => out.push(Some('\n')),
                't' => out.push(Some('\t')),
                '0' => out.push(None),
                '\\' => out.push(Some('\\')),
                other => out.push(Some(other)),
            }
        } else {
            out.push(Some(chars[i]));
            i += 1;
        }
    }
    if out.is_empty() {
        out.push(None);
    }
    out
}

pub fn run_paste(
    args: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
) -> (i32, String, String) {
    let mut serial = false;
    let mut delims_raw = "\t".to_string();
    let mut files = Vec::new();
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
            if arg == "--serial" {
                serial = true;
            } else if arg == "--delimiters" {
                i += 1;
                let Some(val) = args.get(i) else {
                    return (
                        2,
                        String::new(),
                        "paste: --delimiters requires an argument\n".to_string(),
                    );
                };
                delims_raw = val.clone();
            } else if let Some(val) = arg.strip_prefix("--delimiters=") {
                delims_raw = val.to_string();
            } else {
                return (2, String::new(), format!("paste: unknown option '{arg}'\n"));
            }
            i += 1;
            continue;
        }
        if !end_of_opts && arg.starts_with('-') && arg.len() > 1 {
            let chars: Vec<char> = arg[1..].chars().collect();
            let mut j = 0usize;
            while j < chars.len() {
                match chars[j] {
                    's' => serial = true,
                    'd' => {
                        let rest: String = chars[j + 1..].iter().collect();
                        if !rest.is_empty() {
                            delims_raw = rest;
                        } else {
                            i += 1;
                            let Some(next) = args.get(i) else {
                                return (
                                    2,
                                    String::new(),
                                    "paste: -d requires a delimiter list\n".to_string(),
                                );
                            };
                            delims_raw = next.clone();
                        }
                        break;
                    }
                    other => {
                        return (
                            2,
                            String::new(),
                            format!("paste: unknown option '-{other}'\n"),
                        );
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

    if files.is_empty() {
        files.push("-".to_string());
    }

    let delims = parse_paste_delims(&delims_raw);

    enum Source {
        Stdin,
        Lines(Vec<String>),
    }

    let mut sources = Vec::with_capacity(files.len());
    for raw in &files {
        if interrupt_flag.load(AtomicOrdering::SeqCst) {
            return (130, String::new(), "Interrupted\n".to_string());
        }
        if raw == "-" {
            sources.push(Source::Stdin);
        } else {
            match read_bounded_text("paste", raw, cwd, sandbox) {
                Ok(content) => {
                    let lines: Vec<String> = split_lines_preserve(&content)
                        .into_iter()
                        .map(str::to_string)
                        .collect();
                    sources.push(Source::Lines(lines));
                }
                Err(e) => return (1, String::new(), e),
            }
        }
    }

    let stdin_lines: Vec<&str> = split_lines_preserve(stdin);
    let mut stdin_cursor = 0usize;
    let mut out = String::new();
    let mut err = String::new();

    if serial {
        for src in &sources {
            if interrupt_flag.load(AtomicOrdering::SeqCst) {
                return (130, out, "Interrupted\n".to_string());
            }
            let lines: Vec<&str> = match src {
                Source::Stdin => {
                    let slice = &stdin_lines[stdin_cursor..];
                    stdin_cursor = stdin_lines.len();
                    slice.to_vec()
                }
                Source::Lines(v) => v.iter().map(String::as_str).collect(),
            };
            let mut row_buf = String::new();
            for (idx, line) in lines.iter().enumerate() {
                if idx > 0 {
                    if let Some(d) = delims[(idx - 1) % delims.len()] {
                        row_buf.push(d);
                    }
                }
                row_buf.push_str(line);
            }
            row_buf.push('\n');
            if !append_bounded_text(&mut out, &row_buf, "paste", &mut err) {
                return (1, out, err);
            }
        }
    } else {
        let mut file_cursors = vec![0usize; sources.len()];
        loop {
            if interrupt_flag.load(AtomicOrdering::SeqCst) {
                return (130, out, "Interrupted\n".to_string());
            }
            let mut row: Vec<&str> = Vec::with_capacity(sources.len());
            let mut any_present = false;
            for (col_idx, src) in sources.iter().enumerate() {
                match src {
                    Source::Stdin => {
                        if stdin_cursor < stdin_lines.len() {
                            row.push(stdin_lines[stdin_cursor]);
                            stdin_cursor += 1;
                            any_present = true;
                        } else {
                            row.push("");
                        }
                    }
                    Source::Lines(v) => {
                        let c = file_cursors[col_idx];
                        if c < v.len() {
                            row.push(v[c].as_str());
                            file_cursors[col_idx] += 1;
                            any_present = true;
                        } else {
                            row.push("");
                        }
                    }
                }
            }
            if !any_present {
                break;
            }
            let mut row_buf = String::new();
            for (col_idx, val) in row.iter().enumerate() {
                if col_idx > 0 {
                    if let Some(d) = delims[(col_idx - 1) % delims.len()] {
                        row_buf.push(d);
                    }
                }
                row_buf.push_str(val);
            }
            row_buf.push('\n');
            if !append_bounded_text(&mut out, &row_buf, "paste", &mut err) {
                return (1, out, err);
            }
        }
    }

    (0, out, err)
}

pub fn run_comm(
    args: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
) -> (i32, String, String) {
    let mut suppress_1 = false;
    let mut suppress_2 = false;
    let mut suppress_3 = false;
    let mut delim = "\t".to_string();
    let mut files = Vec::new();
    let mut end_of_opts = false;

    for arg in args {
        if !end_of_opts && arg == "--" {
            end_of_opts = true;
            continue;
        }
        if !end_of_opts && arg.starts_with("--") {
            if let Some(val) = arg.strip_prefix("--output-delimiter=") {
                delim = val.to_string();
            } else {
                return (2, String::new(), format!("comm: unknown option '{arg}'\n"));
            }
            continue;
        }
        if !end_of_opts && arg.starts_with('-') && arg.len() > 1 {
            for ch in arg[1..].chars() {
                match ch {
                    '1' => suppress_1 = true,
                    '2' => suppress_2 = true,
                    '3' => suppress_3 = true,
                    other => {
                        return (
                            2,
                            String::new(),
                            format!("comm: unknown option '-{other}'\n"),
                        );
                    }
                }
            }
            continue;
        }
        files.push(arg.clone());
    }

    if files.len() != 2 {
        return (
            2,
            String::new(),
            "comm: requires exactly two file operands\n".to_string(),
        );
    }

    let load_arg = |raw: &str| -> Result<String, String> {
        if raw == "-" {
            if stdin.len() > MAX_TEXT_INPUT_BYTES {
                return Err(format!(
                    "comm: stdin exceeds maximum size ({MAX_TEXT_INPUT_BYTES} bytes)\n"
                ));
            }
            Ok(stdin.to_string())
        } else {
            read_bounded_text("comm", raw, cwd, sandbox)
        }
    };

    let content1 = match load_arg(&files[0]) {
        Ok(c) => c,
        Err(e) => return (1, String::new(), e),
    };
    let content2 = match load_arg(&files[1]) {
        Ok(c) => c,
        Err(e) => return (1, String::new(), e),
    };

    let lines1 = split_lines_preserve(&content1);
    let lines2 = split_lines_preserve(&content2);

    let col2_prefix = if suppress_1 { "" } else { delim.as_str() };
    let col3_prefix = match (suppress_1, suppress_2) {
        (true, true) => String::new(),
        (true, false) | (false, true) => delim.clone(),
        (false, false) => format!("{delim}{delim}"),
    };

    let mut i1 = 0usize;
    let mut i2 = 0usize;
    let mut out = String::new();
    let mut err = String::new();

    while i1 < lines1.len() && i2 < lines2.len() {
        if interrupt_flag.load(AtomicOrdering::SeqCst) {
            return (130, out, "Interrupted\n".to_string());
        }
        match lines1[i1].cmp(lines2[i2]) {
            Ordering::Less => {
                if !suppress_1
                    && (!append_bounded_text(&mut out, lines1[i1], "comm", &mut err)
                        || !append_bounded_text(&mut out, "\n", "comm", &mut err))
                {
                    return (1, out, err);
                }
                i1 += 1;
            }
            Ordering::Greater => {
                if !suppress_2
                    && (!append_bounded_text(&mut out, col2_prefix, "comm", &mut err)
                        || !append_bounded_text(&mut out, lines2[i2], "comm", &mut err)
                        || !append_bounded_text(&mut out, "\n", "comm", &mut err))
                {
                    return (1, out, err);
                }
                i2 += 1;
            }
            Ordering::Equal => {
                if !suppress_3
                    && (!append_bounded_text(&mut out, &col3_prefix, "comm", &mut err)
                        || !append_bounded_text(&mut out, lines1[i1], "comm", &mut err)
                        || !append_bounded_text(&mut out, "\n", "comm", &mut err))
                {
                    return (1, out, err);
                }
                i1 += 1;
                i2 += 1;
            }
        }
    }

    while i1 < lines1.len() {
        if interrupt_flag.load(AtomicOrdering::SeqCst) {
            return (130, out, "Interrupted\n".to_string());
        }
        if !suppress_1
            && (!append_bounded_text(&mut out, lines1[i1], "comm", &mut err)
                || !append_bounded_text(&mut out, "\n", "comm", &mut err))
        {
            return (1, out, err);
        }
        i1 += 1;
    }

    while i2 < lines2.len() {
        if interrupt_flag.load(AtomicOrdering::SeqCst) {
            return (130, out, "Interrupted\n".to_string());
        }
        if !suppress_2
            && (!append_bounded_text(&mut out, col2_prefix, "comm", &mut err)
                || !append_bounded_text(&mut out, lines2[i2], "comm", &mut err)
                || !append_bounded_text(&mut out, "\n", "comm", &mut err))
        {
            return (1, out, err);
        }
        i2 += 1;
    }

    (0, out, err)
}
