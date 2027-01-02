//! Built-in `less` / `more` pager and Git auto-pager request builder.

use std::collections::BTreeMap;
use std::fs;
use std::io::Read;

use crate::builtins::BuiltinContext;
use crate::output::{floor_char_boundary, trim_incomplete_utf8_tail, MAX_PAGER_BYTES};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct PagerOptions {
    pub quit_if_one_screen: bool,
    pub raw_control_chars: bool,
    pub show_line_numbers: bool,
    pub chop_long_lines: bool,
    pub ignore_case: bool,
    pub smart_case: bool,
    pub no_init: bool,
    pub quit_at_eof: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PagerRequest {
    pub content: String,
    pub title: String,
    pub quit_if_one_screen: bool,
    pub raw_control_chars: bool,
    pub show_line_numbers: bool,
    pub chop_long_lines: bool,
    pub ignore_case: bool,
    pub smart_case: bool,
    pub no_init: bool,
    pub quit_at_eof: bool,
    pub initial_line: Option<usize>,
    pub start_at_end: bool,
    pub initial_search: Option<String>,
}

impl PagerRequest {
    pub fn to_json_string(&self) -> String {
        serde_json::json!({
            "content": self.content,
            "title": self.title,
            "quitIfOneScreen": self.quit_if_one_screen,
            "rawControlChars": self.raw_control_chars,
            "showLineNumbers": self.show_line_numbers,
            "chopLongLines": self.chop_long_lines,
            "ignoreCase": self.ignore_case,
            "smartCase": self.smart_case,
            "noInit": self.no_init,
            "quitAtEOF": self.quit_at_eof,
            "initialLine": self.initial_line,
            "startAtEnd": self.start_at_end,
            "initialSearch": self.initial_search,
        })
        .to_string()
    }
}

fn apply_less_flag_char(opts: &mut PagerOptions, ch: char, enabled: bool) -> bool {
    match ch {
        'F' => opts.quit_if_one_screen = enabled,
        'R' | 'r' => opts.raw_control_chars = enabled,
        'N' => opts.show_line_numbers = enabled,
        'S' => opts.chop_long_lines = enabled,
        'i' => opts.smart_case = enabled,
        'I' => opts.ignore_case = enabled,
        'X' => opts.no_init = enabled,
        'E' | 'e' => opts.quit_at_eof = enabled,
        'M' | 'm' | 'g' | 'q' | 'Q' | 's' | 'c' | 'C' => {}
        _ => return false,
    }
    true
}

pub fn parse_less_env(less_env: Option<&str>, mut base: PagerOptions) -> PagerOptions {
    let Some(raw) = less_env else {
        return base;
    };
    let mut iter = raw.split_whitespace().peekable();
    while let Some(tok) = iter.next() {
        if tok == "--" {
            break;
        }
        if let Some(rest) = tok.strip_prefix("+-") {
            for ch in rest.chars() {
                let _ = apply_less_flag_char(&mut base, ch, false);
            }
            continue;
        }
        if tok.starts_with("--") {
            match tok {
                "--LINE-NUMBERS" | "--line-numbers" => base.show_line_numbers = true,
                "--chop-long-lines" => base.chop_long_lines = true,
                "--ignore-case" => base.smart_case = true,
                "--IGNORE-CASE" => base.ignore_case = true,
                "--quit-if-one-screen" => base.quit_if_one_screen = true,
                "--RAW-CONTROL-CHARS" | "--raw-control-chars" => base.raw_control_chars = true,
                "--no-init" => base.no_init = true,
                "--QUIT-AT-EOF" | "--quit-at-eof" => base.quit_at_eof = true,
                _ => {}
            }
            continue;
        }
        if tok == "-P" {
            let _ = iter.next();
            continue;
        }
        if tok.starts_with("-P") {
            continue;
        }
        let flags = tok.strip_prefix('-').unwrap_or(tok);
        let mut chars = flags.chars();
        while let Some(ch) = chars.next() {
            if ch == 'P' {
                if chars.as_str().is_empty() {
                    let _ = iter.next();
                }
                break;
            }
            let _ = apply_less_flag_char(&mut base, ch, true);
        }
    }
    base
}

fn usage_text(cmd_name: &str) -> String {
    format!(
        "Usage: {cmd_name} [options] [+<line>|+G|+/<pattern>] [file ...]\n\
         \n\
         Options:\n\
         \x20 -N, --LINE-NUMBERS       Display line numbers\n\
         \x20 -S, --chop-long-lines    Truncate long lines instead of wrapping\n\
         \x20 -i, --ignore-case        Case-insensitive search unless pattern has uppercase\n\
         \x20 -I, --IGNORE-CASE        Always case-insensitive search\n\
         \x20 -F, --quit-if-one-screen Exit immediately if content fits on one screen\n\
         \x20 -R, --RAW-CONTROL-CHARS  Render ANSI color sequences\n\
         \x20 -X, --no-init            Do not use alternate screen\n\
         \x20 -E, --QUIT-AT-EOF        Exit automatically on second EOF\n\
         \x20 -P <prompt>              Custom status title\n\
         \x20 -h, --help               Show this help\n\
         \x20 -V, --version            Show version\n\
         \n\
         Navigation:\n\
         \x20 j / k / Up / Down        Scroll one line\n\
         \x20 Space / f / PgDn         Forward one page\n\
         \x20 b / PgUp                 Backward one page\n\
         \x20 d / u                    Forward / backward half page\n\
         \x20 g / G / Home / End       Go to start / end of document\n\
         \x20 Left / Right             Scroll horizontally (with -S)\n\
         \x20 /pattern  ?pattern       Search forward / backward\n\
         \x20 n / N                    Next / previous match\n\
         \x20 h                        Toggle pager help\n\
         \x20 q                        Quit\n"
    )
}

pub fn run_less_or_more(
    cmd_name: &str,
    args: &[String],
    ctx: &mut BuiltinContext<'_>,
) -> (i32, String, String) {
    let mut opts = if cmd_name == "more" {
        PagerOptions {
            raw_control_chars: true,
            quit_if_one_screen: true,
            no_init: false,
            quit_at_eof: true,
            ..PagerOptions::default()
        }
    } else {
        let base = PagerOptions {
            raw_control_chars: true,
            quit_if_one_screen: false,
            no_init: false,
            quit_at_eof: false,
            ..PagerOptions::default()
        };
        parse_less_env(ctx.scoped_env.get("LESS").map(String::as_str), base)
    };

    let mut prompt_override: Option<String> = None;
    let mut initial_line: Option<usize> = None;
    let mut start_at_end = false;
    let mut initial_search: Option<String> = None;
    let mut files: Vec<String> = Vec::new();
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
            match arg.as_str() {
                "-h" | "--help" => {
                    return (0, usage_text(cmd_name), String::new());
                }
                "-V" | "--version" => {
                    return (
                        0,
                        format!("{cmd_name} (VibeArbor built-in pager)\n"),
                        String::new(),
                    );
                }
                "--LINE-NUMBERS" | "--line-numbers" => {
                    opts.show_line_numbers = true;
                    i += 1;
                    continue;
                }
                "--chop-long-lines" => {
                    opts.chop_long_lines = true;
                    i += 1;
                    continue;
                }
                "--ignore-case" => {
                    opts.smart_case = true;
                    i += 1;
                    continue;
                }
                "--IGNORE-CASE" => {
                    opts.ignore_case = true;
                    i += 1;
                    continue;
                }
                "--quit-if-one-screen" => {
                    opts.quit_if_one_screen = true;
                    i += 1;
                    continue;
                }
                "--RAW-CONTROL-CHARS" | "--raw-control-chars" => {
                    opts.raw_control_chars = true;
                    i += 1;
                    continue;
                }
                "--no-init" => {
                    opts.no_init = true;
                    i += 1;
                    continue;
                }
                "--QUIT-AT-EOF" | "--quit-at-eof" => {
                    opts.quit_at_eof = true;
                    i += 1;
                    continue;
                }
                s if s.starts_with("--prompt=") => {
                    prompt_override = Some(s.strip_prefix("--prompt=").unwrap_or("").to_string());
                    i += 1;
                    continue;
                }
                s if s.starts_with("--") => {
                    return (
                        1,
                        String::new(),
                        format!("{cmd_name}: invalid option '{s}'\n"),
                    );
                }
                "-P" => {
                    i += 1;
                    if i >= args.len() {
                        return (
                            1,
                            String::new(),
                            format!("{cmd_name}: option requires an argument -- 'P'\n"),
                        );
                    }
                    prompt_override = Some(args[i].clone());
                    i += 1;
                    continue;
                }
                s if s.starts_with("-P") && s.len() > 2 => {
                    prompt_override = Some(s[2..].to_string());
                    i += 1;
                    continue;
                }
                s if s.starts_with('-') && s.len() > 1 => {
                    let mut chars = s[1..].chars();
                    while let Some(ch) = chars.next() {
                        if ch == 'P' {
                            let rest = chars.as_str();
                            if rest.is_empty() {
                                i += 1;
                                if i >= args.len() {
                                    return (
                                        1,
                                        String::new(),
                                        format!("{cmd_name}: option requires an argument -- 'P'\n"),
                                    );
                                }
                                prompt_override = Some(args[i].clone());
                            } else {
                                prompt_override = Some(rest.to_string());
                            }
                            break;
                        }
                        if ch == 'h' {
                            return (0, usage_text(cmd_name), String::new());
                        }
                        if ch == 'V' {
                            return (
                                0,
                                format!("{cmd_name} (VibeArbor built-in pager)\n"),
                                String::new(),
                            );
                        }
                        if !apply_less_flag_char(&mut opts, ch, true) {
                            return (
                                1,
                                String::new(),
                                format!("{cmd_name}: invalid option -- '{ch}'\n"),
                            );
                        }
                    }
                    i += 1;
                    continue;
                }
                "+G" => {
                    start_at_end = true;
                    i += 1;
                    continue;
                }
                "+g" => {
                    initial_line = Some(1);
                    i += 1;
                    continue;
                }
                s if s.starts_with("+/") => {
                    let pat = &s[2..];
                    if !pat.is_empty() {
                        initial_search = Some(pat.to_string());
                    }
                    i += 1;
                    continue;
                }
                s if s.starts_with('+') && s.len() > 1 && s[1..].chars().all(|c| c.is_ascii_digit()) => {
                    let parsed = s[1..]
                        .parse::<u128>()
                        .map(|n| n.min(i64::MAX as u128) as usize)
                        .unwrap_or(i64::MAX as usize);
                    initial_line = Some(parsed.max(1));
                    i += 1;
                    continue;
                }
                _ => {}
            }
        }
        files.push(arg.clone());
        i += 1;
    }

    if files.is_empty() && !ctx.has_stdin_input && ctx.stdin.is_empty() {
        return (
            1,
            String::new(),
            format!("Missing filename (\"{cmd_name} --help\" for help)\n"),
        );
    }

    let mut code = 0;
    let mut err_out = String::new();
    let mut items: Vec<(String, String, bool)> = Vec::new();

    if files.is_empty() {
        items.push(("(stdin)".to_string(), ctx.stdin.to_string(), false));
    } else {
        for raw in &files {
            if raw == "-" {
                items.push(("(stdin)".to_string(), ctx.stdin.to_string(), false));
                continue;
            }
            let path = match ctx.sandbox.resolve_path(ctx.cwd, raw) {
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
            match fs::File::open(&path) {
                Ok(file) => {
                    let mut buf = Vec::new();
                    let cap = (MAX_PAGER_BYTES + 1) as u64;
                    if let Err(err) = file.take(cap).read_to_end(&mut buf) {
                        err_out.push_str(&format!("{cmd_name}: {raw}: {err}\n"));
                        code = 1;
                    } else {
                        let truncated_file = buf.len() > MAX_PAGER_BYTES;
                        let slice = if truncated_file {
                            trim_incomplete_utf8_tail(&buf[..MAX_PAGER_BYTES])
                        } else {
                            &buf[..]
                        };
                        items.push((
                            raw.clone(),
                            String::from_utf8_lossy(slice).into_owned(),
                            truncated_file,
                        ));
                    }
                }
                Err(err) => {
                    err_out.push_str(&format!("{cmd_name}: {raw}: {err}\n"));
                    code = 1;
                }
            }
        }
    }

    let multi = items.len() > 1;
    let mut content = String::new();
    let mut truncated = false;
    for (idx, (label, text, file_trunc)) in items.iter().enumerate() {
        if *file_trunc {
            truncated = true;
        }
        if content.len() >= MAX_PAGER_BYTES {
            truncated = true;
            break;
        }
        if multi {
            if idx > 0 && !content.ends_with('\n') && content.len() < MAX_PAGER_BYTES {
                content.push('\n');
            }
            let header = format!("==> {label} <==\n");
            let avail = MAX_PAGER_BYTES.saturating_sub(content.len());
            if header.len() <= avail {
                content.push_str(&header);
            } else {
                content.push_str(&header[..floor_char_boundary(&header, avail)]);
                truncated = true;
                break;
            }
        }
        let avail = MAX_PAGER_BYTES.saturating_sub(content.len());
        if text.len() <= avail {
            content.push_str(text);
        } else {
            content.push_str(&text[..floor_char_boundary(text, avail)]);
            truncated = true;
            break;
        }
    }
    if truncated {
        err_out.push_str(&format!(
            "{cmd_name}: output truncated at {MAX_PAGER_BYTES} bytes\n"
        ));
    }

    if !ctx.stdout_is_tty {
        return (code, content, err_out);
    }

    if content.is_empty() && code != 0 {
        return (code, String::new(), err_out);
    }
    if content.is_empty() {
        return (0, String::new(), err_out);
    }

    let title = if let Some(custom) = prompt_override {
        custom
    } else if items.len() == 1 {
        items[0].0.clone()
    } else if items.len() > 1 {
        format!("{} (+{} more)", items[0].0, items.len() - 1)
    } else {
        "(stdin)".to_string()
    };

    *ctx.pending_pager = Some(PagerRequest {
        content,
        title,
        quit_if_one_screen: opts.quit_if_one_screen,
        raw_control_chars: opts.raw_control_chars,
        show_line_numbers: opts.show_line_numbers,
        chop_long_lines: opts.chop_long_lines,
        ignore_case: opts.ignore_case,
        smart_case: opts.smart_case,
        no_init: opts.no_init,
        quit_at_eof: opts.quit_at_eof,
        initial_line,
        start_at_end,
        initial_search,
    });

    (code, String::new(), err_out)
}

/// Encodes Git's environment pager policy without FFI string allocations:
/// - `0`: default (`GIT_PAGER` unset, `PAGER` unset or enabled)
/// - `1`: `GIT_PAGER` explicitly set to non-empty, non-`"cat"`
/// - `2`: `GIT_PAGER` explicitly set to `""` or `"cat"`
/// - `3`: `GIT_PAGER` unset and `PAGER` explicitly set to `""` or `"cat"`
pub fn compute_pager_policy(env: &BTreeMap<String, String>) -> u8 {
    if let Some(git_pager) = env.get("GIT_PAGER") {
        let trimmed = git_pager.trim();
        if trimmed.is_empty() || trimmed == "cat" {
            2
        } else {
            1
        }
    } else if let Some(pager) = env.get("PAGER") {
        let trimmed = pager.trim();
        if trimmed.is_empty() || trimmed == "cat" {
            3
        } else {
            0
        }
    } else {
        0
    }
}

pub fn build_git_pager_request_from_approved_signal(
    content: String,
    argv: &[String],
    env: &BTreeMap<String, String>,
) -> PagerRequest {
    let git_base = PagerOptions {
        quit_if_one_screen: true,
        raw_control_chars: true,
        no_init: false,
        quit_at_eof: false,
        ..PagerOptions::default()
    };
    let opts = parse_less_env(env.get("LESS").map(String::as_str), git_base);

    let subcmd = extract_git_subcommand(argv);
    let title = match subcmd {
        Some(sub) => format!("git {sub}"),
        None => "git".to_string(),
    };

    PagerRequest {
        content,
        title,
        quit_if_one_screen: opts.quit_if_one_screen,
        raw_control_chars: opts.raw_control_chars,
        show_line_numbers: opts.show_line_numbers,
        chop_long_lines: opts.chop_long_lines,
        ignore_case: opts.ignore_case,
        smart_case: opts.smart_case,
        no_init: opts.no_init,
        quit_at_eof: opts.quit_at_eof,
        initial_line: None,
        start_at_end: false,
        initial_search: None,
    }
}

#[allow(dead_code)]
pub fn build_git_pager_request(
    content: String,
    argv: &[String],
    env: &BTreeMap<String, String>,
) -> Option<PagerRequest> {
    if matches!(compute_pager_policy(env), 2 | 3) {
        return None;
    }
    Some(build_git_pager_request_from_approved_signal(
        content, argv, env,
    ))
}

fn extract_git_subcommand(argv: &[String]) -> Option<&str> {
    let mut i = 0;
    if let Some(first) = argv.first() {
        let name = std::path::Path::new(first)
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or(first.as_str());
        if name == "git" {
            i = 1;
        }
    }
    while i < argv.len() {
        match argv[i].as_str() {
            "-C" | "-c" => {
                i += 2;
            }
            s if s.starts_with("-c") && s.len() > 2 => {
                i += 1;
            }
            "-p" | "--paginate" | "-P" | "--no-pager" => {
                i += 1;
            }
            s if s.starts_with('-') => {
                i += 1;
            }
            sub => return Some(sub),
        }
    }
    None
}
