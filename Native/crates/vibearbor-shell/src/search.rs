//! Pure-Rust implementations of `grep`, `rg`, and `find`.

use std::borrow::Cow;
use std::collections::VecDeque;
use std::fs;
use std::io::{self, BufRead, BufReader, Cursor, Read};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, SystemTime};

use crate::gitignore::{self, GlobFilter, WalkOptions, WalkStop};
use crate::output::{
    floor_char_boundary, open_text_file_checked, read_file_bounded, read_line_chunk_append,
    skip_rest_of_line, trim_incomplete_utf8_tail, BoundedStringSink, OutputSink, ReadBoundedError,
    SinkError, TextFileCheck, MAX_LINE_BYTES, MAX_OUTPUT_LINES, MAX_PATTERN_FILE_BYTES,
    MAX_SEARCH_FILE_BYTES,
};
use crate::regex_engine::{glob_match, glob_match_path, is_word_char, RegexPattern};
use crate::sandbox::SandboxPolicy;

#[derive(Clone, Copy)]
struct SearchDisplayOpts {
    line_numbers: bool,
    invert: bool,
    files_with_matches: bool,
    files_without_match: bool,
    count_only: bool,
    emit_zero_count: bool,
    only_matching: bool,
    quiet: bool,
    whole_word: bool,
    whole_line: bool,
    fixed_strings: bool,
    before_context: usize,
    after_context: usize,
    max_count: Option<usize>,
}

pub(crate) struct QuietMatchConfig {
    pub regexes: Vec<RegexPattern>,
    pub invert: bool,
    pub fixed_strings: bool,
    pub whole_word: bool,
    pub whole_line: bool,
}

impl QuietMatchConfig {
    pub fn matches_line(&self, line: &str) -> bool {
        line_is_match(
            line,
            &self.regexes,
            self.fixed_strings,
            self.whole_word,
            self.whole_line,
        ) ^ self.invert
    }
}

fn compile_patterns(
    patterns: &[String],
    ignore_case: bool,
    fixed_strings: bool,
    whole_word: bool,
    whole_line: bool,
) -> Result<Vec<RegexPattern>, String> {
    let mut compiled = Vec::with_capacity(patterns.len());
    for pat in patterns {
        let effective = if !fixed_strings {
            if whole_line {
                format!("^(?:{pat})$")
            } else if whole_word {
                format!("\\b(?:{pat})\\b")
            } else {
                pat.clone()
            }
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

fn matching_ranges_with_bounds(
    line: &str,
    regexes: &[RegexPattern],
    fixed_strings: bool,
    whole_word: bool,
    whole_line: bool,
    at_line_start: bool,
    at_line_end: bool,
) -> Vec<(usize, usize)> {
    let mut ranges = Vec::new();
    for re in regexes {
        for (s, e) in re.find_all_matches_with_bounds(line, at_line_start, at_line_end) {
            if fixed_strings && whole_line && !(at_line_start && at_line_end && s == 0 && e == line.len()) {
                continue;
            }
            if fixed_strings && whole_word {
                let left_ok = if s > 0 {
                    !line[..s]
                        .chars()
                        .next_back()
                        .is_some_and(is_word_char)
                } else {
                    at_line_start
                };
                let right_ok = if e < line.len() {
                    !line[e..].chars().next().is_some_and(is_word_char)
                } else {
                    at_line_end
                };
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
    whole_line: bool,
) -> bool {
    line_is_match_with_bounds(line, regexes, fixed_strings, whole_word, whole_line, true, true)
}

fn line_is_match_with_bounds(
    line: &str,
    regexes: &[RegexPattern],
    fixed_strings: bool,
    whole_word: bool,
    whole_line: bool,
    at_line_start: bool,
    at_line_end: bool,
) -> bool {
    if fixed_strings && (whole_word || whole_line) {
        !matching_ranges_with_bounds(
            line,
            regexes,
            true,
            whole_word,
            whole_line,
            at_line_start,
            at_line_end,
        )
        .is_empty()
    } else {
        regexes
            .iter()
            .any(|re| re.is_match_with_bounds(line, at_line_start, at_line_end))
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

enum StreamSearchOutcome {
    Done { matched: bool },
    SinkErr(SinkError),
    IoErr(io::Error),
}

#[derive(Default)]
struct SearchStreamStats {
    printed_any_hunk: bool,
    truncated_lines: usize,
    whole_line_truncated: bool,
}

const LONG_LINE_OVERLAP_BYTES: usize = 4_096;
const LONG_LINE_EXCERPT_BYTES: usize = 4_096;

fn build_long_line_excerpt(
    chunk: &str,
    match_start: usize,
    match_end: usize,
    abs_offset: usize,
) -> String {
    let half = LONG_LINE_EXCERPT_BYTES / 2;
    let mut ex_start = match_start.saturating_sub(half);
    let mut ex_end = ex_start
        .saturating_add(LONG_LINE_EXCERPT_BYTES)
        .min(chunk.len());
    if ex_end < match_end {
        ex_end = match_end.min(chunk.len());
        ex_start = ex_end.saturating_sub(LONG_LINE_EXCERPT_BYTES);
    }
    while ex_start < chunk.len() && !chunk.is_char_boundary(ex_start) {
        ex_start += 1;
    }
    let ex_end = floor_char_boundary(chunk, ex_end);
    let excerpt = if ex_start <= ex_end {
        &chunk[ex_start..ex_end]
    } else {
        ""
    };
    format!("{excerpt} [line truncated at {MAX_LINE_BYTES} bytes; match at byte {abs_offset}]")
}

#[allow(clippy::too_many_arguments)]
fn emit_matched_display_line(
    label: Option<&str>,
    line_no: usize,
    display_line: &str,
    truncated: bool,
    opts: SearchDisplayOpts,
    out: &mut dyn OutputSink,
    before_buf: &mut VecDeque<(usize, String, bool)>,
    last_emitted_line: &mut Option<usize>,
    after_remaining: &mut usize,
    stats: &mut SearchStreamStats,
) -> Result<(), SinkError> {
    let has_context = opts.before_context > 0 || opts.after_context > 0;
    for (b_no, b_line, b_trunc) in before_buf.drain(..) {
        if last_emitted_line.is_some_and(|prev| b_no <= prev) {
            continue;
        }
        if has_context {
            if let Some(prev) = *last_emitted_line {
                if b_no > prev + 1 {
                    out.write_line("--")?;
                }
            } else if stats.printed_any_hunk {
                out.write_line("--")?;
            }
            stats.printed_any_hunk = true;
        }
        *last_emitted_line = Some(b_no);
        if b_trunc {
            stats.truncated_lines += 1;
        }
        let lno = opts.line_numbers.then_some(b_no);
        let formatted = format_line_prefix(label, lno, '-', &b_line);
        out.write_str(&formatted)?;
    }

    if has_context {
        if let Some(prev) = *last_emitted_line {
            if line_no > prev + 1 {
                out.write_line("--")?;
            }
        } else if stats.printed_any_hunk {
            out.write_line("--")?;
        }
        stats.printed_any_hunk = true;
    }
    *last_emitted_line = Some(line_no);
    if truncated {
        stats.truncated_lines += 1;
    }
    let lno = opts.line_numbers.then_some(line_no);
    let formatted = format_line_prefix(label, lno, ':', display_line);
    out.write_str(&formatted)?;
    *after_remaining = opts.after_context;
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn emit_non_match_display_line(
    label: Option<&str>,
    line_no: usize,
    display_line: Cow<'_, str>,
    truncated: bool,
    opts: SearchDisplayOpts,
    out: &mut dyn OutputSink,
    before_cap: usize,
    before_buf: &mut VecDeque<(usize, String, bool)>,
    last_emitted_line: &mut Option<usize>,
    after_remaining: &mut usize,
    stats: &mut SearchStreamStats,
) -> Result<(), SinkError> {
    if *after_remaining > 0 {
        stats.printed_any_hunk = true;
        *last_emitted_line = Some(line_no);
        if truncated {
            stats.truncated_lines += 1;
        }
        let lno = opts.line_numbers.then_some(line_no);
        let formatted = format_line_prefix(label, lno, '-', &display_line);
        out.write_str(&formatted)?;
        *after_remaining -= 1;
    } else if before_cap > 0 {
        if before_buf.len() == before_cap {
            before_buf.pop_front();
        }
        before_buf.push_back((line_no, display_line.into_owned(), truncated));
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn search_reader_streaming<R: BufRead>(
    reader: &mut R,
    label: Option<&str>,
    l_label: &str,
    regexes: &[RegexPattern],
    opts: SearchDisplayOpts,
    out: &mut dyn OutputSink,
    stats: &mut SearchStreamStats,
    interrupt_flag: &AtomicBool,
) -> StreamSearchOutcome {
    let mut line_buf = Vec::with_capacity(4096);
    let mut line_no = 0usize;
    let mut match_count = 0usize;
    let mut matched = false;

    let before_cap = if opts.count_only
        || opts.files_with_matches
        || opts.files_without_match
        || opts.only_matching
        || opts.quiet
    {
        0
    } else {
        opts.before_context.min(MAX_OUTPUT_LINES)
    };
    let mut before_buf: VecDeque<(usize, String, bool)> =
        VecDeque::with_capacity(before_cap.min(64));
    let mut after_remaining = 0usize;
    let mut last_emitted_line: Option<usize> = None;

    loop {
        if interrupt_flag.load(Ordering::SeqCst) {
            return StreamSearchOutcome::SinkErr(SinkError::Interrupted);
        }
        if out.is_broken() {
            return StreamSearchOutcome::SinkErr(SinkError::BrokenPipe);
        }
        let max_reached = opts.max_count.is_some_and(|m| match_count >= m);
        if max_reached && after_remaining == 0 {
            break;
        }

        line_buf.clear();
        let mut status = match read_line_chunk_append(reader, &mut line_buf, MAX_LINE_BYTES) {
            Ok(s) => s,
            Err(e) => return StreamSearchOutcome::IoErr(e),
        };
        if status.eof {
            break;
        }
        line_no += 1;

        if !status.more_on_line {
            // Fast path: complete line fit within MAX_LINE_BYTES.
            let raw_cow = String::from_utf8_lossy(&line_buf);
            let raw_line: &str = &raw_cow;

            let hit = if max_reached {
                false
            } else {
                line_is_match(
                    raw_line,
                    regexes,
                    opts.fixed_strings,
                    opts.whole_word,
                    opts.whole_line,
                ) ^ opts.invert
            };

            if hit {
                matched = true;
                match_count += 1;
                if opts.quiet || opts.files_without_match {
                    return StreamSearchOutcome::Done { matched: true };
                }
                if opts.files_with_matches {
                    if let Err(e) = out.write_line(l_label) {
                        return StreamSearchOutcome::SinkErr(e);
                    }
                    return StreamSearchOutcome::Done { matched: true };
                }
                if opts.count_only {
                    continue;
                }
                if opts.only_matching {
                    if !opts.invert {
                        let ranges = matching_ranges_with_bounds(
                            raw_line,
                            regexes,
                            opts.fixed_strings,
                            opts.whole_word,
                            opts.whole_line,
                            true,
                            true,
                        );
                        for (s, e) in ranges {
                            let piece = &raw_line[s..e];
                            if piece.is_empty() {
                                continue;
                            }
                            let lno = opts.line_numbers.then_some(line_no);
                            let formatted = format_line_prefix(label, lno, ':', piece);
                            if let Err(err) = out.write_str(&formatted) {
                                return StreamSearchOutcome::SinkErr(err);
                            }
                        }
                    }
                    continue;
                }

                if let Err(e) = emit_matched_display_line(
                    label,
                    line_no,
                    raw_line,
                    false,
                    opts,
                    out,
                    &mut before_buf,
                    &mut last_emitted_line,
                    &mut after_remaining,
                    stats,
                ) {
                    return StreamSearchOutcome::SinkErr(e);
                }
            } else if let Err(e) = emit_non_match_display_line(
                label,
                line_no,
                Cow::Borrowed(raw_line),
                false,
                opts,
                out,
                before_cap,
                &mut before_buf,
                &mut last_emitted_line,
                &mut after_remaining,
                stats,
            ) {
                return StreamSearchOutcome::SinkErr(e);
            }
            continue;
        }

        // Long-line path (> MAX_LINE_BYTES): sliding-window bounded RAM search.
        if opts.whole_line || max_reached {
            if opts.whole_line {
                stats.whole_line_truncated = true;
            }
            if after_remaining > 0 {
                let valid_prefix = trim_incomplete_utf8_tail(&line_buf);
                let prefix_cow = String::from_utf8_lossy(valid_prefix);
                let display = format!("{prefix_cow} [line truncated at {MAX_LINE_BYTES} bytes]");
                if let Err(e) = emit_non_match_display_line(
                    label,
                    line_no,
                    Cow::Owned(display),
                    true,
                    opts,
                    out,
                    before_cap,
                    &mut before_buf,
                    &mut last_emitted_line,
                    &mut after_remaining,
                    stats,
                ) {
                    return StreamSearchOutcome::SinkErr(e);
                }
            }
            if let Err(e) = skip_rest_of_line(reader) {
                return StreamSearchOutcome::IoErr(e);
            }
            continue;
        }

        let need_saved_prefix = opts.invert || after_remaining > 0 || before_cap > 0;
        let mut saved_prefix: Option<String> = None;
        let mut chunk_abs_start = 0usize;
        let mut chunk_lossy_start = 0usize;
        let mut is_first_chunk = true;
        let mut line_matched_positive = false;
        let mut line_emitted = false;
        let mut last_emitted_lossy_end = 0usize;

        loop {
            if !is_first_chunk {
                if interrupt_flag.load(Ordering::SeqCst) {
                    return StreamSearchOutcome::SinkErr(SinkError::Interrupted);
                }
                if out.is_broken() {
                    return StreamSearchOutcome::SinkErr(SinkError::BrokenPipe);
                }
                status = match read_line_chunk_append(reader, &mut line_buf, MAX_LINE_BYTES) {
                    Ok(s) => s,
                    Err(e) => return StreamSearchOutcome::IoErr(e),
                };
            }

            let is_last_chunk = !status.more_on_line;
            let valid_len = if is_last_chunk {
                line_buf.len()
            } else {
                trim_incomplete_utf8_tail(&line_buf).len()
            };
            let raw_cow = String::from_utf8_lossy(&line_buf[..valid_len]);
            let raw_line: &str = &raw_cow;

            if is_first_chunk && need_saved_prefix {
                saved_prefix = Some(raw_line.to_string());
            }

            if opts.only_matching
                && !opts.invert
                && !opts.quiet
                && !opts.files_without_match
                && !opts.files_with_matches
                && !opts.count_only
            {
                let ranges = matching_ranges_with_bounds(
                    raw_line,
                    regexes,
                    opts.fixed_strings,
                    opts.whole_word,
                    opts.whole_line,
                    is_first_chunk,
                    is_last_chunk,
                );
                for (s, e) in ranges {
                    let lossy_s = chunk_lossy_start + s;
                    let lossy_e = chunk_lossy_start + e;
                    if lossy_s < last_emitted_lossy_end {
                        continue;
                    }
                    let piece = &raw_line[s..e];
                    if piece.is_empty() {
                        continue;
                    }
                    last_emitted_lossy_end = lossy_e;
                    if !line_matched_positive {
                        line_matched_positive = true;
                        matched = true;
                        match_count += 1;
                    }
                    let lno = opts.line_numbers.then_some(line_no);
                    let formatted = format_line_prefix(label, lno, ':', piece);
                    if let Err(err) = out.write_str(&formatted) {
                        return StreamSearchOutcome::SinkErr(err);
                    }
                }
            } else {
                let hit_positive = line_is_match_with_bounds(
                    raw_line,
                    regexes,
                    opts.fixed_strings,
                    opts.whole_word,
                    opts.whole_line,
                    is_first_chunk,
                    is_last_chunk,
                );

                if hit_positive {
                    line_matched_positive = true;
                    if opts.invert {
                        if !is_last_chunk {
                            if let Err(e) = skip_rest_of_line(reader) {
                                return StreamSearchOutcome::IoErr(e);
                            }
                        }
                        break;
                    }

                    matched = true;
                    match_count += 1;
                    if opts.quiet || opts.files_without_match {
                        return StreamSearchOutcome::Done { matched: true };
                    }
                    if opts.files_with_matches {
                        if let Err(e) = out.write_line(l_label) {
                            return StreamSearchOutcome::SinkErr(e);
                        }
                        return StreamSearchOutcome::Done { matched: true };
                    }
                    if opts.count_only || opts.only_matching {
                        if !is_last_chunk {
                            if let Err(e) = skip_rest_of_line(reader) {
                                return StreamSearchOutcome::IoErr(e);
                            }
                        }
                        break;
                    }

                    let display_line = if is_first_chunk {
                        format!("{raw_line} [line truncated at {MAX_LINE_BYTES} bytes]")
                    } else {
                        let ranges = matching_ranges_with_bounds(
                            raw_line,
                            regexes,
                            opts.fixed_strings,
                            opts.whole_word,
                            opts.whole_line,
                            is_first_chunk,
                            is_last_chunk,
                        );
                        if let Some(&(s, e)) = ranges.first() {
                            build_long_line_excerpt(raw_line, s, e, chunk_abs_start + s)
                        } else {
                            format!(
                                "[line truncated at {MAX_LINE_BYTES} bytes; match at byte {chunk_abs_start}]"
                            )
                        }
                    };
                    if let Err(e) = emit_matched_display_line(
                        label,
                        line_no,
                        &display_line,
                        true,
                        opts,
                        out,
                        &mut before_buf,
                        &mut last_emitted_line,
                        &mut after_remaining,
                        stats,
                    ) {
                        return StreamSearchOutcome::SinkErr(e);
                    }
                    line_emitted = true;
                    if !is_last_chunk {
                        if let Err(e) = skip_rest_of_line(reader) {
                            return StreamSearchOutcome::IoErr(e);
                        }
                    }
                    break;
                }
            }

            if is_last_chunk {
                break;
            }

            // Carry trailing LONG_LINE_OVERLAP_BYTES (plus any incomplete UTF-8 tail bytes).
            let mut overlap_start = valid_len.saturating_sub(LONG_LINE_OVERLAP_BYTES);
            while overlap_start < valid_len && (line_buf[overlap_start] & 0xC0) == 0x80 {
                overlap_start += 1;
            }
            chunk_lossy_start += String::from_utf8_lossy(&line_buf[..overlap_start]).len();
            let kept_len = line_buf.len() - overlap_start;
            line_buf.copy_within(overlap_start.., 0);
            line_buf.truncate(kept_len);
            chunk_abs_start += overlap_start;
            is_first_chunk = false;
        }

        if opts.invert && !line_matched_positive {
            matched = true;
            match_count += 1;
            if opts.quiet || opts.files_without_match {
                return StreamSearchOutcome::Done { matched: true };
            }
            if opts.files_with_matches {
                if let Err(e) = out.write_line(l_label) {
                    return StreamSearchOutcome::SinkErr(e);
                }
                return StreamSearchOutcome::Done { matched: true };
            }
            if !opts.count_only && !opts.only_matching {
                let prefix = saved_prefix.as_deref().unwrap_or("");
                let display_line = format!("{prefix} [line truncated at {MAX_LINE_BYTES} bytes]");
                if let Err(e) = emit_matched_display_line(
                    label,
                    line_no,
                    &display_line,
                    true,
                    opts,
                    out,
                    &mut before_buf,
                    &mut last_emitted_line,
                    &mut after_remaining,
                    stats,
                ) {
                    return StreamSearchOutcome::SinkErr(e);
                }
            }
        } else if !line_emitted && !opts.only_matching {
            let hit = line_matched_positive ^ opts.invert;
            if !hit
                && !opts.count_only
                && !opts.files_with_matches
                && !opts.files_without_match
                && !opts.quiet
            {
                let prefix = saved_prefix.as_deref().unwrap_or("");
                let display_line = format!("{prefix} [line truncated at {MAX_LINE_BYTES} bytes]");
                if let Err(e) = emit_non_match_display_line(
                    label,
                    line_no,
                    Cow::Owned(display_line),
                    true,
                    opts,
                    out,
                    before_cap,
                    &mut before_buf,
                    &mut last_emitted_line,
                    &mut after_remaining,
                    stats,
                ) {
                    return StreamSearchOutcome::SinkErr(e);
                }
            }
        }
    }

    if !matched {
        if opts.files_without_match && !opts.quiet {
            if let Err(e) = out.write_line(l_label) {
                return StreamSearchOutcome::SinkErr(e);
            }
            return StreamSearchOutcome::Done { matched: false };
        }
        if opts.count_only
            && opts.emit_zero_count
            && !opts.quiet
            && !opts.files_with_matches
        {
            let count_line = match label {
                Some(lbl) => format!("{lbl}:0"),
                None => "0".to_string(),
            };
            if let Err(e) = out.write_line(&count_line) {
                return StreamSearchOutcome::SinkErr(e);
            }
        }
        return StreamSearchOutcome::Done { matched: false };
    }

    if opts.files_without_match {
        return StreamSearchOutcome::Done { matched: true };
    }

    if opts.count_only {
        let count_line = match label {
            Some(lbl) => format!("{lbl}:{match_count}"),
            None => format!("{match_count}"),
        };
        if let Err(e) = out.write_line(&count_line) {
            return StreamSearchOutcome::SinkErr(e);
        }
    }

    StreamSearchOutcome::Done { matched: true }
}

fn parse_usize_opt(val: &str, cmd: &str, flag: &str) -> Result<usize, String> {
    val.parse::<usize>()
        .map_err(|_| format!("{cmd}: invalid number '{val}' for {flag}\n"))
}

struct ParsedGrep {
    recursive: bool,
    no_messages: bool,
    filename_mode: Option<bool>,
    display_opts: SearchDisplayOpts,
    regexes: Vec<RegexPattern>,
    include_globs: Vec<String>,
    exclude_globs: Vec<String>,
    exclude_dir_globs: Vec<String>,
    paths: Vec<String>,
}

fn parse_grep_args(
    args: &[String],
    cwd: &Path,
    sandbox: &SandboxPolicy,
) -> Result<ParsedGrep, (i32, String)> {
    let mut ignore_case = false;
    let mut line_numbers = false;
    let mut recursive = false;
    let mut invert = false;
    let mut files_with_matches = false;
    let mut files_without_match = false;
    let mut fixed_strings = false;
    let mut count_only = false;
    let mut only_matching = false;
    let mut quiet = false;
    let mut no_messages = false;
    let mut whole_word = false;
    let mut whole_line = false;
    let mut filename_mode: Option<bool> = None;
    let mut before_context = 0usize;
    let mut after_context = 0usize;
    let mut max_count: Option<usize> = None;
    let mut patterns: Vec<String> = Vec::new();
    let mut has_pattern_spec = false;
    let mut include_globs: Vec<String> = Vec::new();
    let mut exclude_globs: Vec<String> = Vec::new();
    let mut exclude_dir_globs: Vec<String> = Vec::new();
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
                    return Err((2, "grep: option requires an argument -- e\n".to_string()));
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
                    return Err((2, "grep: option requires an argument -- f\n".to_string()));
                }
                match read_pattern_file(&args[i], cwd, sandbox) {
                    Ok(mut pats) => patterns.append(&mut pats),
                    Err(err) => return Err((2, format!("grep: {err}\n"))),
                }
                has_pattern_spec = true;
                i += 1;
                continue;
            }
            if let Some(f) = arg.strip_prefix("--file=") {
                match read_pattern_file(f, cwd, sandbox) {
                    Ok(mut pats) => patterns.append(&mut pats),
                    Err(err) => return Err((2, format!("grep: {err}\n"))),
                }
                has_pattern_spec = true;
                i += 1;
                continue;
            }
            if arg == "-A" || arg == "--after-context" {
                i += 1;
                if i >= args.len() {
                    return Err((2, "grep: option requires an argument -- A\n".to_string()));
                }
                after_context = parse_usize_opt(&args[i], "grep", "-A").map_err(|e| (2, e))?;
                i += 1;
                continue;
            }
            if let Some(v) = arg.strip_prefix("--after-context=") {
                after_context =
                    parse_usize_opt(v, "grep", "--after-context").map_err(|e| (2, e))?;
                i += 1;
                continue;
            }
            if let Some(v) = arg.strip_prefix("-A") {
                if !v.is_empty() && v.chars().all(|c| c.is_ascii_digit()) {
                    after_context = parse_usize_opt(v, "grep", "-A").map_err(|e| (2, e))?;
                    i += 1;
                    continue;
                }
            }
            if arg == "-B" || arg == "--before-context" {
                i += 1;
                if i >= args.len() {
                    return Err((2, "grep: option requires an argument -- B\n".to_string()));
                }
                before_context = parse_usize_opt(&args[i], "grep", "-B").map_err(|e| (2, e))?;
                i += 1;
                continue;
            }
            if let Some(v) = arg.strip_prefix("--before-context=") {
                before_context =
                    parse_usize_opt(v, "grep", "--before-context").map_err(|e| (2, e))?;
                i += 1;
                continue;
            }
            if let Some(v) = arg.strip_prefix("-B") {
                if !v.is_empty() && v.chars().all(|c| c.is_ascii_digit()) {
                    before_context = parse_usize_opt(v, "grep", "-B").map_err(|e| (2, e))?;
                    i += 1;
                    continue;
                }
            }
            if arg == "-C" || arg == "--context" {
                i += 1;
                if i >= args.len() {
                    return Err((2, "grep: option requires an argument -- C\n".to_string()));
                }
                let n = parse_usize_opt(&args[i], "grep", "-C").map_err(|e| (2, e))?;
                before_context = n;
                after_context = n;
                i += 1;
                continue;
            }
            if let Some(v) = arg.strip_prefix("--context=") {
                let n = parse_usize_opt(v, "grep", "--context").map_err(|e| (2, e))?;
                before_context = n;
                after_context = n;
                i += 1;
                continue;
            }
            if let Some(v) = arg.strip_prefix("-C") {
                if !v.is_empty() && v.chars().all(|c| c.is_ascii_digit()) {
                    let n = parse_usize_opt(v, "grep", "-C").map_err(|e| (2, e))?;
                    before_context = n;
                    after_context = n;
                    i += 1;
                    continue;
                }
            }
            if arg == "-m" || arg == "--max-count" {
                i += 1;
                if i >= args.len() {
                    return Err((2, "grep: option requires an argument -- m\n".to_string()));
                }
                max_count = Some(parse_usize_opt(&args[i], "grep", "-m").map_err(|e| (2, e))?);
                i += 1;
                continue;
            }
            if let Some(v) = arg.strip_prefix("--max-count=") {
                max_count =
                    Some(parse_usize_opt(v, "grep", "--max-count").map_err(|e| (2, e))?);
                i += 1;
                continue;
            }
            if let Some(v) = arg.strip_prefix("-m") {
                if !v.is_empty() && v.chars().all(|c| c.is_ascii_digit()) {
                    max_count =
                        Some(parse_usize_opt(v, "grep", "-m").map_err(|e| (2, e))?);
                    i += 1;
                    continue;
                }
            }
            if arg == "--include" {
                i += 1;
                if i >= args.len() {
                    return Err((
                        2,
                        "grep: option '--include' requires an argument\n".to_string(),
                    ));
                }
                include_globs.push(args[i].clone());
                i += 1;
                continue;
            }
            if let Some(g) = arg.strip_prefix("--include=") {
                include_globs.push(g.to_string());
                i += 1;
                continue;
            }
            if arg == "--exclude" {
                i += 1;
                if i >= args.len() {
                    return Err((
                        2,
                        "grep: option '--exclude' requires an argument\n".to_string(),
                    ));
                }
                exclude_globs.push(args[i].clone());
                i += 1;
                continue;
            }
            if let Some(g) = arg.strip_prefix("--exclude=") {
                exclude_globs.push(g.to_string());
                i += 1;
                continue;
            }
            if arg == "--exclude-dir" {
                i += 1;
                if i >= args.len() {
                    return Err((
                        2,
                        "grep: option '--exclude-dir' requires an argument\n".to_string(),
                    ));
                }
                let trimmed = args[i].trim_end_matches('/');
                exclude_dir_globs.push(if trimmed.is_empty() {
                    args[i].clone()
                } else {
                    trimmed.to_string()
                });
                i += 1;
                continue;
            }
            if let Some(g) = arg.strip_prefix("--exclude-dir=") {
                let trimmed = g.trim_end_matches('/');
                exclude_dir_globs.push(if trimmed.is_empty() {
                    g.to_string()
                } else {
                    trimmed.to_string()
                });
                i += 1;
                continue;
            }
            match arg.as_str() {
                "--extended-regexp" | "--binary-files=without-match" => {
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
                    files_without_match = false;
                    i += 1;
                    continue;
                }
                "--files-without-match" => {
                    files_without_match = true;
                    files_with_matches = false;
                    i += 1;
                    continue;
                }
                "--line-regexp" => {
                    whole_line = true;
                    i += 1;
                    continue;
                }
                "--no-messages" => {
                    no_messages = true;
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
            if arg.starts_with("--") {
                return Err((2, format!("grep: unrecognized option '{arg}'\n")));
            }
            if arg.starts_with('-') && arg.len() > 1 {
                let mut chars = arg[1..].chars();
                while let Some(ch) = chars.next() {
                    match ch {
                        'i' => ignore_case = true,
                        'n' => line_numbers = true,
                        'r' | 'R' => recursive = true,
                        'v' => invert = true,
                        'l' => {
                            files_with_matches = true;
                            files_without_match = false;
                        }
                        'L' => {
                            files_without_match = true;
                            files_with_matches = false;
                        }
                        'F' => fixed_strings = true,
                        'E' | 'I' => {}
                        's' => no_messages = true,
                        'x' => whole_line = true,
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
                                    return Err((
                                        2,
                                        "grep: option requires an argument -- e\n".to_string(),
                                    ));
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
                                    return Err((
                                        2,
                                        "grep: option requires an argument -- f\n".to_string(),
                                    ));
                                }
                                args[i].clone()
                            };
                            match read_pattern_file(&file_arg, cwd, sandbox) {
                                Ok(mut pats) => patterns.append(&mut pats),
                                Err(err) => return Err((2, format!("grep: {err}\n"))),
                            }
                            has_pattern_spec = true;
                            break;
                        }
                        _ => {
                            return Err((2, format!("grep: invalid option -- '{ch}'\n")));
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
        return Err((2, "grep: missing pattern\n".to_string()));
    }
    let regexes = compile_patterns(
        &patterns,
        ignore_case,
        fixed_strings,
        whole_word,
        whole_line,
    )
    .map_err(|err| (2, format!("grep: invalid pattern: {err}\n")))?;

    Ok(ParsedGrep {
        recursive,
        no_messages,
        filename_mode,
        display_opts: SearchDisplayOpts {
            line_numbers,
            invert,
            files_with_matches,
            files_without_match,
            count_only,
            emit_zero_count: true,
            only_matching,
            quiet,
            whole_word,
            whole_line,
            fixed_strings,
            before_context,
            after_context,
            max_count,
        },
        regexes,
        include_globs,
        exclude_globs,
        exclude_dir_globs,
        paths,
    })
}

fn search_limit_warning(cmd: &str, bytes_cap: usize, lines_cap: usize) -> String {
    format!(
        "{cmd}: output truncated at {bytes_cap} bytes / {lines_cap} lines (narrow your search, use rg, --exclude-dir=node_modules, --exclude='*.map', or pipe to head)\n"
    )
}

fn emit_search_summary_notes(
    cmd: &str,
    skipped_large_count: usize,
    truncated_line_count: usize,
    whole_line_truncated: bool,
    quiet: bool,
    no_messages: bool,
    err_out: &mut String,
) {
    if quiet {
        return;
    }
    if skipped_large_count > 0 && !no_messages {
        err_out.push_str(&format!(
            "{cmd}: skipped {skipped_large_count} file(s) exceeding {MAX_SEARCH_FILE_BYTES} bytes\n"
        ));
    }
    if truncated_line_count > 0 {
        err_out.push_str(&format!(
            "{cmd}: {truncated_line_count} matched line(s) truncated at {MAX_LINE_BYTES} bytes\n"
        ));
    }
    if whole_line_truncated {
        err_out.push_str(&format!(
            "{cmd}: -x/--line-regexp cannot verify full-line equality past {MAX_LINE_BYTES} bytes\n"
        ));
    }
}

pub fn run_grep(
    args: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
) -> (i32, String, String) {
    let mut sink = BoundedStringSink::default_bounded();
    let (code, err) = run_grep_to_sink(args, stdin, cwd, sandbox, interrupt_flag, &mut sink);
    (code, sink.take_string(), err)
}

pub fn run_grep_to_sink(
    args: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
    out: &mut dyn OutputSink,
) -> (i32, String) {
    let parsed = match parse_grep_args(args, cwd, sandbox) {
        Ok(p) => p,
        Err((code, err)) => return (code, err),
    };

    if parsed.paths.is_empty() {
        let mut err_out = String::new();
        let mut stats = SearchStreamStats::default();
        let lbl = if parsed.filename_mode == Some(true) {
            Some("(standard input)")
        } else {
            None
        };
        let mut reader = BufReader::new(Cursor::new(stdin.as_bytes()));
        return match search_reader_streaming(
            &mut reader,
            lbl,
            "(standard input)",
            &parsed.regexes,
            parsed.display_opts,
            out,
            &mut stats,
            interrupt_flag,
        ) {
            StreamSearchOutcome::Done { matched } => {
                emit_search_summary_notes(
                    "grep",
                    0,
                    stats.truncated_lines,
                    stats.whole_line_truncated,
                    parsed.display_opts.quiet,
                    parsed.no_messages,
                    &mut err_out,
                );
                let selected = if parsed.display_opts.files_without_match {
                    !matched
                } else {
                    matched
                };
                (if selected { 0 } else { 1 }, err_out)
            }
            StreamSearchOutcome::SinkErr(SinkError::Interrupted) => (130, "Interrupted\n".to_string()),
            StreamSearchOutcome::SinkErr(SinkError::BrokenPipe) => (141, err_out),
            StreamSearchOutcome::SinkErr(SinkError::LimitReached {
                bytes_cap,
                lines_cap,
            }) => {
                err_out.push_str(&search_limit_warning("grep", bytes_cap, lines_cap));
                (2, err_out)
            }
            StreamSearchOutcome::IoErr(e) => (2, format!("grep: (standard input): {e}\n")),
        };
    }

    let show_filename = parsed.filename_mode.unwrap_or_else(|| {
        if parsed.recursive {
            return true;
        }
        if parsed.include_globs.is_empty() && parsed.exclude_globs.is_empty() {
            return parsed.paths.len() > 1;
        }
        let matching_explicit = parsed
            .paths
            .iter()
            .filter(|raw| {
                if raw.as_str() == "-" {
                    return true;
                }
                let basename = Path::new(raw.as_str())
                    .file_name()
                    .map(|n| n.to_string_lossy().into_owned())
                    .unwrap_or_default();
                grep_file_matches_globs(
                    &basename,
                    raw,
                    &parsed.include_globs,
                    &parsed.exclude_globs,
                )
            })
            .count();
        matching_explicit > 1
    });
    let quiet = parsed.display_opts.quiet;

    struct GrepRunState {
        err_out: String,
        had_error: bool,
        matched_any: bool,
        skipped_large_count: usize,
        stream_stats: SearchStreamStats,
    }

    let mut state = GrepRunState {
        err_out: String::new(),
        had_error: false,
        matched_any: false,
        skipped_large_count: 0,
        stream_stats: SearchStreamStats::default(),
    };

    #[allow(clippy::too_many_arguments)]
    fn grep_search_single_target(
        path: Option<&Path>,
        label: &str,
        show_filename: bool,
        stdin: &str,
        parsed: &ParsedGrep,
        out: &mut dyn OutputSink,
        state: &mut GrepRunState,
        interrupt_flag: &AtomicBool,
    ) -> Result<(), (i32, String)> {
        if interrupt_flag.load(Ordering::SeqCst) {
            return Err((130, "Interrupted\n".to_string()));
        }
        if out.is_broken() {
            return Err((141, state.err_out.clone()));
        }
        let target_label = show_filename.then_some(label);
        let outcome = if let Some(p) = path {
            match open_text_file_checked(p, MAX_SEARCH_FILE_BYTES) {
                Ok(TextFileCheck::SkippedTooLarge(_)) => {
                    state.skipped_large_count += 1;
                    return Ok(());
                }
                Ok(TextFileCheck::SkippedBinary | TextFileCheck::SkippedNonRegular) => return Ok(()),
                Ok(TextFileCheck::Reader(reader)) => {
                    let mut bounded = reader.take(MAX_SEARCH_FILE_BYTES);
                    search_reader_streaming(
                        &mut bounded,
                        target_label,
                        label,
                        &parsed.regexes,
                        parsed.display_opts,
                        out,
                        &mut state.stream_stats,
                        interrupt_flag,
                    )
                }
                Err(err) => {
                    state.had_error = true;
                    if !parsed.no_messages {
                        state.err_out.push_str(&format!("grep: {label}: {err}\n"));
                    }
                    return Ok(());
                }
            }
        } else {
            let mut reader = BufReader::new(Cursor::new(stdin.as_bytes()));
            search_reader_streaming(
                &mut reader,
                target_label,
                label,
                &parsed.regexes,
                parsed.display_opts,
                out,
                &mut state.stream_stats,
                interrupt_flag,
            )
        };

        match outcome {
            StreamSearchOutcome::Done { matched } => {
                let selected = if parsed.display_opts.files_without_match {
                    !matched
                } else {
                    matched
                };
                if selected {
                    state.matched_any = true;
                    if parsed.display_opts.quiet {
                        return Err((0, String::new()));
                    }
                }
                Ok(())
            }
            StreamSearchOutcome::SinkErr(SinkError::Interrupted) => {
                Err((130, "Interrupted\n".to_string()))
            }
            StreamSearchOutcome::SinkErr(SinkError::BrokenPipe) => {
                Err((141, state.err_out.clone()))
            }
            StreamSearchOutcome::SinkErr(SinkError::LimitReached {
                bytes_cap,
                lines_cap,
            }) => {
                state
                    .err_out
                    .push_str(&search_limit_warning("grep", bytes_cap, lines_cap));
                Err((2, state.err_out.clone()))
            }
            StreamSearchOutcome::IoErr(err) => {
                state.had_error = true;
                if !parsed.no_messages {
                    state.err_out.push_str(&format!("grep: {label}: {err}\n"));
                }
                Ok(())
            }
        }
    }

    for raw in &parsed.paths {
        if interrupt_flag.load(Ordering::SeqCst) {
            return (130, "Interrupted\n".to_string());
        }
        if raw == "-" {
            if let Err(early) = grep_search_single_target(
                None,
                "-",
                show_filename,
                stdin,
                &parsed,
                out,
                &mut state,
                interrupt_flag,
            ) {
                return early;
            }
            continue;
        }
        let resolved = match sandbox.resolve_path(cwd, raw) {
            Ok(p) => p,
            Err(err) => {
                state.had_error = true;
                if !parsed.no_messages {
                    state.err_out.push_str(&format!("grep: {err}\n"));
                }
                continue;
            }
        };
        if resolved.is_dir() {
            if !parsed.recursive {
                state.had_error = true;
                if !parsed.no_messages {
                    state.err_out.push_str(&format!("grep: {raw}: Is a directory\n"));
                }
                continue;
            }
            let allow_git_dir = Path::new(raw).components().any(|c| {
                c.as_os_str()
                    .to_string_lossy()
                    .eq_ignore_ascii_case(".git")
            });
            let mut early_exit: Option<(i32, String)> = None;
            let walk_res = walk_grep_recursive(
                &resolved,
                Path::new(raw),
                &parsed.include_globs,
                &parsed.exclude_globs,
                &parsed.exclude_dir_globs,
                allow_git_dir,
                sandbox,
                interrupt_flag,
                &mut |file_path, disp_str| {
                    if let Err(early) = grep_search_single_target(
                        Some(&file_path),
                        &disp_str,
                        show_filename,
                        stdin,
                        &parsed,
                        out,
                        &mut state,
                        interrupt_flag,
                    ) {
                        let stop = if early.0 == 130 {
                            WalkStop::Interrupted
                        } else {
                            WalkStop::Stopped
                        };
                        early_exit = Some(early);
                        return Err(stop);
                    }
                    Ok(())
                },
            );
            if let Some(early) = early_exit {
                return early;
            }
            if matches!(walk_res, Err(WalkStop::Interrupted)) {
                return (130, "Interrupted\n".to_string());
            }
        } else {
            let basename = Path::new(raw)
                .file_name()
                .or_else(|| resolved.file_name())
                .map(|n| n.to_string_lossy().into_owned())
                .unwrap_or_default();
            if grep_file_matches_globs(&basename, raw, &parsed.include_globs, &parsed.exclude_globs)
            {
                if let Err(early) = grep_search_single_target(
                    Some(&resolved),
                    raw,
                    show_filename,
                    stdin,
                    &parsed,
                    out,
                    &mut state,
                    interrupt_flag,
                ) {
                    return early;
                }
            }
        }
    }

    emit_search_summary_notes(
        "grep",
        state.skipped_large_count,
        state.stream_stats.truncated_lines,
        state.stream_stats.whole_line_truncated,
        quiet,
        parsed.no_messages,
        &mut state.err_out,
    );

    let code = if state.had_error {
        2
    } else if state.matched_any {
        0
    } else {
        1
    };
    (code, state.err_out)
}

fn read_pattern_file(raw: &str, cwd: &Path, sandbox: &SandboxPolicy) -> Result<Vec<String>, String> {
    let path = sandbox.resolve_path(cwd, raw)?;
    match read_file_bounded(&path, MAX_PATTERN_FILE_BYTES) {
        Ok(bytes) => {
            let content = String::from_utf8_lossy(&bytes);
            Ok(content
                .lines()
                .map(|l| l.trim_end_matches('\r').to_string())
                .collect())
        }
        Err(ReadBoundedError::IsDirectory) => Err(format!("{raw}: Is a directory")),
        Err(ReadBoundedError::TooLarge(_)) => Err(format!(
            "{raw}: pattern file exceeds maximum size ({MAX_PATTERN_FILE_BYTES} bytes)"
        )),
        Err(ReadBoundedError::Io(e)) => Err(format!("{raw}: {e}")),
    }
}

fn grep_glob_matches(glob: &str, basename: &str, rel_path: &str) -> bool {
    if glob.contains('/') {
        let norm_glob = glob.strip_prefix("./").unwrap_or(glob);
        let norm_rel = rel_path.replace('\\', "/");
        let norm_rel = norm_rel.strip_prefix("./").unwrap_or(&norm_rel);
        glob_match_path(norm_glob, norm_rel)
    } else {
        glob_match(glob, basename)
    }
}

fn grep_file_matches_globs(
    basename: &str,
    rel_path: &str,
    include_globs: &[String],
    exclude_globs: &[String],
) -> bool {
    if !include_globs.is_empty()
        && !include_globs
            .iter()
            .any(|g| grep_glob_matches(g, basename, rel_path))
    {
        return false;
    }
    if exclude_globs
        .iter()
        .any(|g| grep_glob_matches(g, basename, rel_path))
    {
        return false;
    }
    true
}

#[allow(clippy::too_many_arguments)]
fn walk_grep_recursive<F>(
    dir: &Path,
    display: &Path,
    include_globs: &[String],
    exclude_globs: &[String],
    exclude_dir_globs: &[String],
    allow_git_dir: bool,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
    on_file: &mut F,
) -> Result<(), WalkStop>
where
    F: FnMut(PathBuf, String) -> Result<(), WalkStop>,
{
    if interrupt_flag.load(Ordering::SeqCst) {
        return Err(WalkStop::Interrupted);
    }
    if !dir.starts_with(&sandbox.root) || sandbox.is_protected_db_path(dir) {
        return Ok(());
    }
    let Ok(entries) = fs::read_dir(dir) else {
        return Ok(());
    };
    let mut sorted: Vec<_> = entries.filter_map(Result::ok).collect();
    sorted.sort_by_key(|e| e.file_name());
    for entry in sorted {
        if interrupt_flag.load(Ordering::SeqCst) {
            return Err(WalkStop::Interrupted);
        }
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
        let name = entry.file_name();
        let name_str = name.to_string_lossy();
        let disp = display.join(&name);
        if ft.is_dir() {
            if !allow_git_dir && name_str.eq_ignore_ascii_case(".git") {
                continue;
            }
            if exclude_dir_globs.iter().any(|g| glob_match(g, &name_str)) {
                continue;
            }
            walk_grep_recursive(
                &path,
                &disp,
                include_globs,
                exclude_globs,
                exclude_dir_globs,
                allow_git_dir,
                sandbox,
                interrupt_flag,
                on_file,
            )?;
        } else if ft.is_file() {
            let disp_str = disp.to_string_lossy().into_owned();
            if grep_file_matches_globs(&name_str, &disp_str, include_globs, exclude_globs) {
                on_file(path, disp_str)?;
            }
        }
    }
    Ok(())
}

fn rg_type_globs(type_name: &str) -> Option<&'static [&'static str]> {
    match type_name {
        "ts" | "typescript" => Some(&["*.ts", "*.mts", "*.cts"]),
        "js" | "javascript" => Some(&["*.js", "*.mjs", "*.cjs"]),
        "tsx" => Some(&["*.tsx"]),
        "jsx" => Some(&["*.jsx"]),
        "swift" => Some(&["*.swift"]),
        "rs" | "rust" => Some(&["*.rs"]),
        "py" | "python" => Some(&["*.py", "*.pyi"]),
        "json" => Some(&["*.json"]),
        "md" | "markdown" => Some(&["*.md", "*.markdown"]),
        "toml" => Some(&["*.toml"]),
        "yaml" => Some(&["*.yaml", "*.yml"]),
        "yml" => Some(&["*.yml"]),
        "html" => Some(&["*.html", "*.htm"]),
        "css" => Some(&["*.css"]),
        "sh" | "shell" => Some(&["*.sh", "*.bash", "*.zsh"]),
        "sql" => Some(&["*.sql"]),
        "go" => Some(&["*.go"]),
        "c" => Some(&["*.c"]),
        "cpp" => Some(&["*.cpp", "*.cc", "*.cxx", "*.hpp", "*.hh"]),
        "h" => Some(&["*.h", "*.hpp"]),
        "txt" => Some(&["*.txt"]),
        _ => None,
    }
}

struct ParsedRg {
    list_files_only: bool,
    walk_opts: WalkOptions,
    globs: Vec<GlobFilter>,
    type_globs: Vec<GlobFilter>,
    raw_roots: Vec<String>,
    no_explicit_path: bool,
    display_opts: SearchDisplayOpts,
    regexes: Vec<RegexPattern>,
}

fn parse_rg_args(args: &[String]) -> Result<ParsedRg, (i32, String)> {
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
    let mut max_count: Option<usize> = None;
    let mut include_hidden = false;
    let mut no_ignore = false;
    let mut unrestricted = 0usize;
    let mut globs: Vec<GlobFilter> = Vec::new();
    let mut type_globs: Vec<GlobFilter> = Vec::new();
    let mut patterns: Vec<String> = Vec::new();
    let mut has_pattern_spec = false;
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
            if arg == "--hidden" {
                include_hidden = true;
                i += 1;
                continue;
            }
            if arg == "--no-ignore" || arg == "--no-ignore-vcs" {
                no_ignore = true;
                i += 1;
                continue;
            }
            if arg == "--unrestricted" {
                unrestricted += 1;
                i += 1;
                continue;
            }
            if arg == "-e" || arg == "--regexp" {
                i += 1;
                if i >= args.len() {
                    return Err((2, "rg: --regexp requires an argument\n".to_string()));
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
            if arg == "-t" || arg == "--type" {
                i += 1;
                if i >= args.len() {
                    return Err((2, "rg: --type requires an argument\n".to_string()));
                }
                let Some(exts) = rg_type_globs(&args[i]) else {
                    return Err((2, format!("rg: unrecognized file type: {}\n", args[i])));
                };
                for pat in exts {
                    type_globs.push(GlobFilter::parse(pat));
                }
                i += 1;
                continue;
            }
            if let Some(t) = arg.strip_prefix("--type=") {
                let Some(exts) = rg_type_globs(t) else {
                    return Err((2, format!("rg: unrecognized file type: {t}\n")));
                };
                for pat in exts {
                    type_globs.push(GlobFilter::parse(pat));
                }
                i += 1;
                continue;
            }
            if arg == "-m" || arg == "--max-count" {
                i += 1;
                if i >= args.len() {
                    return Err((2, "rg: --max-count requires an argument\n".to_string()));
                }
                max_count = Some(parse_usize_opt(&args[i], "rg", "-m").map_err(|e| (2, e))?);
                i += 1;
                continue;
            }
            if let Some(v) = arg.strip_prefix("--max-count=") {
                max_count = Some(parse_usize_opt(v, "rg", "--max-count").map_err(|e| (2, e))?);
                i += 1;
                continue;
            }
            if let Some(v) = arg.strip_prefix("-m") {
                if !v.is_empty() && v.chars().all(|c| c.is_ascii_digit()) {
                    max_count = Some(parse_usize_opt(v, "rg", "-m").map_err(|e| (2, e))?);
                    i += 1;
                    continue;
                }
            }
            if arg == "-g" || arg == "--glob" {
                i += 1;
                if i >= args.len() {
                    return Err((2, "rg: --glob requires an argument\n".to_string()));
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
                    return Err((2, "rg: --after-context requires an argument\n".to_string()));
                }
                after_context = parse_usize_opt(&args[i], "rg", "-A").map_err(|e| (2, e))?;
                i += 1;
                continue;
            }
            if let Some(v) = arg.strip_prefix("--after-context=") {
                after_context =
                    parse_usize_opt(v, "rg", "--after-context").map_err(|e| (2, e))?;
                i += 1;
                continue;
            }
            if let Some(v) = arg.strip_prefix("-A") {
                if !v.is_empty() && v.chars().all(|c| c.is_ascii_digit()) {
                    after_context = parse_usize_opt(v, "rg", "-A").map_err(|e| (2, e))?;
                    i += 1;
                    continue;
                }
            }
            if arg == "-B" || arg == "--before-context" {
                i += 1;
                if i >= args.len() {
                    return Err((2, "rg: --before-context requires an argument\n".to_string()));
                }
                before_context = parse_usize_opt(&args[i], "rg", "-B").map_err(|e| (2, e))?;
                i += 1;
                continue;
            }
            if let Some(v) = arg.strip_prefix("--before-context=") {
                before_context =
                    parse_usize_opt(v, "rg", "--before-context").map_err(|e| (2, e))?;
                i += 1;
                continue;
            }
            if let Some(v) = arg.strip_prefix("-B") {
                if !v.is_empty() && v.chars().all(|c| c.is_ascii_digit()) {
                    before_context = parse_usize_opt(v, "rg", "-B").map_err(|e| (2, e))?;
                    i += 1;
                    continue;
                }
            }
            if arg == "-C" || arg == "--context" {
                i += 1;
                if i >= args.len() {
                    return Err((2, "rg: --context requires an argument\n".to_string()));
                }
                let n = parse_usize_opt(&args[i], "rg", "-C").map_err(|e| (2, e))?;
                before_context = n;
                after_context = n;
                i += 1;
                continue;
            }
            if let Some(v) = arg.strip_prefix("--context=") {
                let n = parse_usize_opt(v, "rg", "--context").map_err(|e| (2, e))?;
                before_context = n;
                after_context = n;
                i += 1;
                continue;
            }
            if let Some(v) = arg.strip_prefix("-C") {
                if !v.is_empty() && v.chars().all(|c| c.is_ascii_digit()) {
                    let n = parse_usize_opt(v, "rg", "-C").map_err(|e| (2, e))?;
                    before_context = n;
                    after_context = n;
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
                let mut chars = arg[1..].chars();
                while let Some(ch) = chars.next() {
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
                        'u' => unrestricted += 1,
                        'e' => {
                            let rest = chars.as_str();
                            if !rest.is_empty() {
                                patterns.push(rest.to_string());
                            } else {
                                i += 1;
                                if i >= args.len() {
                                    return Err((
                                        2,
                                        "rg: --regexp requires an argument\n".to_string(),
                                    ));
                                }
                                patterns.push(args[i].clone());
                            }
                            has_pattern_spec = true;
                            break;
                        }
                        't' => {
                            let rest = chars.as_str();
                            let t_name = if !rest.is_empty() {
                                rest.to_string()
                            } else {
                                i += 1;
                                if i >= args.len() {
                                    return Err((
                                        2,
                                        "rg: --type requires an argument\n".to_string(),
                                    ));
                                }
                                args[i].clone()
                            };
                            let Some(exts) = rg_type_globs(&t_name) else {
                                return Err((
                                    2,
                                    format!("rg: unrecognized file type: {t_name}\n"),
                                ));
                            };
                            for pat in exts {
                                type_globs.push(GlobFilter::parse(pat));
                            }
                            break;
                        }
                        _ => return Err((2, format!("rg: unknown flag '-{ch}'\n"))),
                    }
                }
                i += 1;
                continue;
            }
        }
        positional.push(arg.clone());
        i += 1;
    }

    let walk_opts = WalkOptions {
        include_hidden: include_hidden || unrestricted >= 2,
        no_ignore: no_ignore || unrestricted >= 1,
    };

    if list_files_only {
        let raw_roots: Vec<String> = if positional.is_empty() {
            vec![".".to_string()]
        } else {
            positional
        };
        return Ok(ParsedRg {
            list_files_only: true,
            walk_opts,
            globs,
            type_globs,
            raw_roots,
            no_explicit_path: false,
            display_opts: SearchDisplayOpts {
                line_numbers,
                invert,
                files_with_matches,
                files_without_match: false,
                count_only,
                emit_zero_count: false,
                only_matching,
                quiet,
                whole_word,
                whole_line: false,
                fixed_strings,
                before_context,
                after_context,
                max_count,
            },
            regexes: Vec::new(),
        });
    }

    let raw_roots: Vec<String> = if has_pattern_spec {
        if positional.is_empty() {
            vec![".".to_string()]
        } else {
            positional.clone()
        }
    } else {
        let Some(pat_str) = positional.first() else {
            return Err((2, "rg: missing search pattern\n".to_string()));
        };
        patterns.push(pat_str.clone());
        if positional.len() <= 1 {
            vec![".".to_string()]
        } else {
            positional[1..].to_vec()
        }
    };

    let regexes = compile_patterns(&patterns, ignore_case, fixed_strings, whole_word, false)
        .map_err(|err| (2, format!("rg: invalid regex: {err}\n")))?;

    let no_explicit_path = if has_pattern_spec {
        positional.is_empty()
    } else {
        positional.len() == 1
    };

    Ok(ParsedRg {
        list_files_only: false,
        walk_opts,
        globs,
        type_globs,
        raw_roots,
        no_explicit_path,
        display_opts: SearchDisplayOpts {
            line_numbers,
            invert,
            files_with_matches,
            files_without_match: false,
            count_only,
            emit_zero_count: false,
            only_matching,
            quiet,
            whole_word,
            whole_line: false,
            fixed_strings,
            before_context,
            after_context,
            max_count,
        },
        regexes,
    })
}

/// Returns a streaming line matcher if `cmd` (`grep` or `rg`) is invoked in quiet mode reading stdin.
pub(crate) fn try_prepare_quiet_pipeline_matcher(
    cmd: &str,
    args: &[String],
    cwd: &Path,
    sandbox: &SandboxPolicy,
) -> Option<QuietMatchConfig> {
    match cmd {
        "grep" => {
            let parsed = parse_grep_args(args, cwd, sandbox).ok()?;
            let stdin_only =
                parsed.paths.is_empty() || (parsed.paths.len() == 1 && parsed.paths[0] == "-");
            if !parsed.display_opts.quiet
                || parsed.display_opts.files_without_match
                || !stdin_only
            {
                return None;
            }
            Some(QuietMatchConfig {
                regexes: parsed.regexes,
                invert: parsed.display_opts.invert,
                fixed_strings: parsed.display_opts.fixed_strings,
                whole_word: parsed.display_opts.whole_word,
                whole_line: parsed.display_opts.whole_line,
            })
        }
        "rg" => {
            let parsed = parse_rg_args(args).ok()?;
            if parsed.list_files_only || !parsed.display_opts.quiet || !parsed.no_explicit_path {
                return None;
            }
            Some(QuietMatchConfig {
                regexes: parsed.regexes,
                invert: parsed.display_opts.invert,
                fixed_strings: parsed.display_opts.fixed_strings,
                whole_word: parsed.display_opts.whole_word,
                whole_line: parsed.display_opts.whole_line,
            })
        }
        _ => None,
    }
}

pub fn run_rg(
    args: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
) -> (i32, String, String) {
    let mut sink = BoundedStringSink::default_bounded();
    let (code, err) = run_rg_to_sink(args, stdin, cwd, sandbox, interrupt_flag, &mut sink);
    (code, sink.take_string(), err)
}

pub fn run_rg_to_sink(
    args: &[String],
    stdin: &str,
    cwd: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
    out: &mut dyn OutputSink,
) -> (i32, String) {
    let parsed = match parse_rg_args(args) {
        Ok(p) => p,
        Err((code, err)) => return (code, err),
    };

    let matches_type = |p: &Path, disp: &str| -> bool {
        if parsed.type_globs.is_empty() {
            return true;
        }
        let fname = p
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_default();
        gitignore::should_include_with_globs(&parsed.type_globs, disp, &fname)
    };

    if parsed.list_files_only {
        let mut roots = Vec::with_capacity(parsed.raw_roots.len());
        for r in &parsed.raw_roots {
            match sandbox.resolve_path(cwd, r) {
                Ok(p) => roots.push(p),
                Err(err) => return (2, format!("rg: {err}\n")),
            }
        }
        let display_roots: Vec<PathBuf> = parsed.raw_roots.iter().map(PathBuf::from).collect();
        let mut any_file = false;
        let mut sink_err: Option<SinkError> = None;
        let walk_res = gitignore::walk_files_streaming(
            &roots,
            &display_roots,
            &parsed.globs,
            parsed.walk_opts,
            sandbox,
            interrupt_flag,
            |path, disp| {
                if !matches_type(&path, &disp) {
                    return Ok(());
                }
                any_file = true;
                if let Err(e) = out.write_line(&disp) {
                    sink_err = Some(e);
                    return Err(if matches!(e, SinkError::Interrupted) {
                        WalkStop::Interrupted
                    } else {
                        WalkStop::Stopped
                    });
                }
                Ok(())
            },
        );
        if let Some(err) = sink_err {
            return match err {
                SinkError::Interrupted => (130, "Interrupted\n".to_string()),
                SinkError::BrokenPipe => (141, String::new()),
                SinkError::LimitReached {
                    bytes_cap,
                    lines_cap,
                } => (2, search_limit_warning("rg", bytes_cap, lines_cap)),
            };
        }
        if matches!(walk_res, Err(WalkStop::Interrupted)) {
            return (130, "Interrupted\n".to_string());
        }
        return (if any_file { 0 } else { 1 }, String::new());
    }

    let mut err_out = String::new();
    let mut stream_stats = SearchStreamStats::default();

    // If stdin was piped and no explicit path was passed, search stdin (like ripgrep).
    if parsed.no_explicit_path && !stdin.is_empty() {
        let mut stdin_opts = parsed.display_opts;
        stdin_opts.emit_zero_count = true;
        let mut reader = BufReader::new(Cursor::new(stdin.as_bytes()));
        return match search_reader_streaming(
            &mut reader,
            None,
            "<stdin>",
            &parsed.regexes,
            stdin_opts,
            out,
            &mut stream_stats,
            interrupt_flag,
        ) {
            StreamSearchOutcome::Done { matched } => {
                emit_search_summary_notes(
                    "rg",
                    0,
                    stream_stats.truncated_lines,
                    stream_stats.whole_line_truncated,
                    parsed.display_opts.quiet,
                    false,
                    &mut err_out,
                );
                (if matched { 0 } else { 1 }, err_out)
            }
            StreamSearchOutcome::SinkErr(SinkError::Interrupted) => (130, "Interrupted\n".to_string()),
            StreamSearchOutcome::SinkErr(SinkError::BrokenPipe) => (141, err_out),
            StreamSearchOutcome::SinkErr(SinkError::LimitReached {
                bytes_cap,
                lines_cap,
            }) => {
                err_out.push_str(&search_limit_warning("rg", bytes_cap, lines_cap));
                (2, err_out)
            }
            StreamSearchOutcome::IoErr(e) => (2, format!("rg: <stdin>: {e}\n")),
        };
    }

    let mut roots = Vec::with_capacity(parsed.raw_roots.len());
    for r in &parsed.raw_roots {
        match sandbox.resolve_path(cwd, r) {
            Ok(p) => roots.push(p),
            Err(err) => return (2, format!("rg: {err}\n")),
        }
    }
    let display_roots: Vec<PathBuf> = parsed.raw_roots.iter().map(PathBuf::from).collect();

    let show_file_prefix = roots.len() > 1 || !roots[0].is_file();
    let mut matched_any = false;
    let mut skipped_large_count = 0usize;
    let mut early_exit: Option<(i32, String)> = None;

    let walk_res = gitignore::walk_files_streaming(
        &roots,
        &display_roots,
        &parsed.globs,
        parsed.walk_opts,
        sandbox,
        interrupt_flag,
        |path, display| {
            if interrupt_flag.load(Ordering::SeqCst) {
                early_exit = Some((130, "Interrupted\n".to_string()));
                return Err(WalkStop::Interrupted);
            }
            if out.is_broken() {
                early_exit = Some((141, err_out.clone()));
                return Err(WalkStop::Stopped);
            }
            if !matches_type(&path, &display) {
                return Ok(());
            }

            let reader = match open_text_file_checked(&path, MAX_SEARCH_FILE_BYTES) {
                Ok(TextFileCheck::SkippedTooLarge(_)) => {
                    skipped_large_count += 1;
                    return Ok(());
                }
                Ok(TextFileCheck::SkippedBinary | TextFileCheck::SkippedNonRegular) => return Ok(()),
                Ok(TextFileCheck::Reader(r)) => r,
                Err(_) => return Ok(()),
            };
            let mut bounded = reader.take(MAX_SEARCH_FILE_BYTES);
            let label = show_file_prefix.then_some(display.as_str());

            match search_reader_streaming(
                &mut bounded,
                label,
                &display,
                &parsed.regexes,
                parsed.display_opts,
                out,
                &mut stream_stats,
                interrupt_flag,
            ) {
                StreamSearchOutcome::Done { matched } => {
                    if matched {
                        matched_any = true;
                        if parsed.display_opts.quiet {
                            early_exit = Some((0, String::new()));
                            return Err(WalkStop::Stopped);
                        }
                    }
                    Ok(())
                }
                StreamSearchOutcome::SinkErr(SinkError::Interrupted) => {
                    early_exit = Some((130, "Interrupted\n".to_string()));
                    Err(WalkStop::Interrupted)
                }
                StreamSearchOutcome::SinkErr(SinkError::BrokenPipe) => {
                    early_exit = Some((141, err_out.clone()));
                    Err(WalkStop::Stopped)
                }
                StreamSearchOutcome::SinkErr(SinkError::LimitReached {
                    bytes_cap,
                    lines_cap,
                }) => {
                    err_out.push_str(&search_limit_warning("rg", bytes_cap, lines_cap));
                    early_exit = Some((2, err_out.clone()));
                    Err(WalkStop::Stopped)
                }
                StreamSearchOutcome::IoErr(_) => Ok(()),
            }
        },
    );

    if let Some(early) = early_exit {
        return early;
    }
    if matches!(walk_res, Err(WalkStop::Interrupted)) {
        return (130, "Interrupted\n".to_string());
    }

    emit_search_summary_notes(
        "rg",
        skipped_large_count,
        stream_stats.truncated_lines,
        stream_stats.whole_line_truncated,
        parsed.display_opts.quiet,
        false,
        &mut err_out,
    );

    (if matched_any { 0 } else { 1 }, err_out)
}

#[derive(Clone, Copy)]
enum CmpKind {
    Lt,
    Eq,
    Gt,
}

#[derive(Clone, Copy)]
struct SizeSpec {
    cmp: CmpKind,
    count: u64,
    unit: u64,
}

#[derive(Clone, Copy)]
struct MtimeSpec {
    cmp: CmpKind,
    days: u64,
}

enum FindExpr {
    True,
    Not(Box<FindExpr>),
    And(Box<FindExpr>, Box<FindExpr>),
    Or(Box<FindExpr>, Box<FindExpr>),
    Name { pat: String, ci: bool },
    Path { pat: String, ci: bool },
    Type(char),
    Empty,
    Size(SizeSpec),
    Mtime(MtimeSpec),
    Prune,
    Print { nul: bool },
    Delete,
}

impl FindExpr {
    fn has_explicit_output_or_delete(&self) -> bool {
        match self {
            FindExpr::Print { .. } | FindExpr::Delete => true,
            FindExpr::Not(a) => a.has_explicit_output_or_delete(),
            FindExpr::And(a, b) | FindExpr::Or(a, b) => {
                a.has_explicit_output_or_delete() || b.has_explicit_output_or_delete()
            }
            _ => false,
        }
    }

    fn has_delete(&self) -> bool {
        match self {
            FindExpr::Delete => true,
            FindExpr::Not(a) => a.has_delete(),
            FindExpr::And(a, b) | FindExpr::Or(a, b) => a.has_delete() || b.has_delete(),
            _ => false,
        }
    }
}

fn parse_find_cmp_prefix(raw: &str) -> (CmpKind, &str) {
    if let Some(rest) = raw.strip_prefix('+') {
        (CmpKind::Gt, rest)
    } else if let Some(rest) = raw.strip_prefix('-') {
        (CmpKind::Lt, rest)
    } else {
        (CmpKind::Eq, raw)
    }
}

fn parse_find_size(raw: &str) -> Result<SizeSpec, String> {
    let (cmp, rest) = parse_find_cmp_prefix(raw);
    if rest.is_empty() {
        return Err(format!("find: invalid argument `{raw}' to `-size'\n"));
    }
    let (num_str, unit) = match rest.as_bytes().last().copied() {
        Some(b'c') => (&rest[..rest.len() - 1], 1u64),
        Some(b'w') => (&rest[..rest.len() - 1], 2u64),
        Some(b'b') => (&rest[..rest.len() - 1], 512u64),
        Some(b'k') => (&rest[..rest.len() - 1], 1024u64),
        Some(b'M') => (&rest[..rest.len() - 1], 1024u64 * 1024),
        Some(b'G') => (&rest[..rest.len() - 1], 1024u64 * 1024 * 1024),
        Some(b) if b.is_ascii_digit() => (rest, 512u64),
        _ => return Err(format!("find: invalid argument `{raw}' to `-size'\n")),
    };
    let count = num_str
        .parse::<u64>()
        .map_err(|_| format!("find: invalid argument `{raw}' to `-size'\n"))?;
    Ok(SizeSpec { cmp, count, unit })
}

fn parse_find_mtime(raw: &str) -> Result<MtimeSpec, String> {
    let (cmp, rest) = parse_find_cmp_prefix(raw);
    let days = rest
        .parse::<u64>()
        .map_err(|_| format!("find: invalid argument `{raw}' to `-mtime'\n"))?;
    Ok(MtimeSpec { cmp, days })
}

const MAX_FIND_PARSE_DEPTH: usize = 64;

struct FindParser<'a> {
    tokens: &'a [String],
    pos: usize,
    maxdepth: Option<usize>,
    mindepth: Option<usize>,
    depth_first: bool,
}

impl<'a> FindParser<'a> {
    fn peek(&self) -> Option<&str> {
        self.tokens.get(self.pos).map(String::as_str)
    }

    fn next_arg(&mut self, pred: &str) -> Result<String, String> {
        if self.pos >= self.tokens.len() {
            return Err(format!("find: missing argument to `{pred}'\n"));
        }
        let s = self.tokens[self.pos].clone();
        self.pos += 1;
        Ok(s)
    }

    fn parse_or(&mut self, depth: usize) -> Result<FindExpr, String> {
        if depth > MAX_FIND_PARSE_DEPTH {
            return Err(format!(
                "find: expression nesting depth exceeds maximum ({MAX_FIND_PARSE_DEPTH})\n"
            ));
        }
        let mut lhs = self.parse_and(depth)?;
        while matches!(self.peek(), Some("-o" | "-or")) {
            self.pos += 1;
            let rhs = self.parse_and(depth)?;
            lhs = FindExpr::Or(Box::new(lhs), Box::new(rhs));
        }
        Ok(lhs)
    }

    fn parse_and(&mut self, depth: usize) -> Result<FindExpr, String> {
        let mut lhs = self.parse_not(depth)?;
        loop {
            if matches!(self.peek(), Some("-a" | "-and")) {
                self.pos += 1;
                let rhs = self.parse_not(depth)?;
                lhs = FindExpr::And(Box::new(lhs), Box::new(rhs));
                continue;
            }
            match self.peek() {
                None | Some("-o" | "-or" | ")") => break,
                _ => {
                    let rhs = self.parse_not(depth)?;
                    lhs = FindExpr::And(Box::new(lhs), Box::new(rhs));
                }
            }
        }
        Ok(lhs)
    }

    fn parse_not(&mut self, depth: usize) -> Result<FindExpr, String> {
        if depth > MAX_FIND_PARSE_DEPTH {
            return Err(format!(
                "find: expression nesting depth exceeds maximum ({MAX_FIND_PARSE_DEPTH})\n"
            ));
        }
        if matches!(self.peek(), Some("!" | "-not")) {
            self.pos += 1;
            let inner = self.parse_not(depth + 1)?;
            return Ok(FindExpr::Not(Box::new(inner)));
        }
        self.parse_primary(depth)
    }

    fn parse_primary(&mut self, depth: usize) -> Result<FindExpr, String> {
        if depth > MAX_FIND_PARSE_DEPTH {
            return Err(format!(
                "find: expression nesting depth exceeds maximum ({MAX_FIND_PARSE_DEPTH})\n"
            ));
        }
        let Some(tok) = self.peek().map(str::to_owned) else {
            return Err("find: expected expression\n".to_string());
        };
        self.pos += 1;
        match tok.as_str() {
            "(" => {
                if self.peek() == Some(")") {
                    return Err("find: invalid empty parentheses\n".to_string());
                }
                let inner = self.parse_or(depth + 1)?;
                if self.peek() != Some(")") {
                    return Err("find: missing closing ')'\n".to_string());
                }
                self.pos += 1;
                Ok(inner)
            }
            ")" => Err("find: unexpected ')'\n".to_string()),
            "-o" | "-or" | "-a" | "-and" => {
                Err(format!("find: invalid expression near `{tok}'\n"))
            }
            "-name" => Ok(FindExpr::Name {
                pat: self.next_arg("-name")?,
                ci: false,
            }),
            "-iname" => Ok(FindExpr::Name {
                pat: self.next_arg("-iname")?,
                ci: true,
            }),
            "-path" => Ok(FindExpr::Path {
                pat: self.next_arg("-path")?,
                ci: false,
            }),
            "-ipath" => Ok(FindExpr::Path {
                pat: self.next_arg("-ipath")?,
                ci: true,
            }),
            "-type" => {
                let t = self.next_arg("-type")?;
                let mut chars = t.chars();
                match (chars.next(), chars.next()) {
                    (Some(c @ ('f' | 'd' | 'l')), None) => Ok(FindExpr::Type(c)),
                    _ => Err(format!("find: unknown argument to -type: {t}\n")),
                }
            }
            "-empty" => Ok(FindExpr::Empty),
            "-size" => {
                let raw = self.next_arg("-size")?;
                Ok(FindExpr::Size(parse_find_size(&raw)?))
            }
            "-mtime" => {
                let raw = self.next_arg("-mtime")?;
                Ok(FindExpr::Mtime(parse_find_mtime(&raw)?))
            }
            "-prune" => Ok(FindExpr::Prune),
            "-print" => Ok(FindExpr::Print { nul: false }),
            "-print0" => Ok(FindExpr::Print { nul: true }),
            "-delete" => Ok(FindExpr::Delete),
            "-depth" => {
                self.depth_first = true;
                Ok(FindExpr::True)
            }
            "-maxdepth" => {
                let raw = self.next_arg("-maxdepth")?;
                let d = raw
                    .parse::<usize>()
                    .map_err(|_| format!("find: invalid maxdepth '{raw}'\n"))?;
                self.maxdepth = Some(d);
                Ok(FindExpr::True)
            }
            "-mindepth" => {
                let raw = self.next_arg("-mindepth")?;
                let d = raw
                    .parse::<usize>()
                    .map_err(|_| format!("find: invalid mindepth '{raw}'\n"))?;
                self.mindepth = Some(d);
                Ok(FindExpr::True)
            }
            other => Err(format!("find: unknown predicate `{other}'\n")),
        }
    }
}

fn resolve_find_root(cwd: &Path, raw: &str, sandbox: &SandboxPolicy) -> Result<PathBuf, String> {
    if raw != "." && raw != ".." && raw != "/" && !raw.ends_with('/') {
        let p = Path::new(raw);
        if let Some(name) = p.file_name() {
            let parent_resolved = match p.parent() {
                Some(parent) if !parent.as_os_str().is_empty() => {
                    sandbox.resolve_path(cwd, &parent.to_string_lossy())?
                }
                _ => cwd.to_path_buf(),
            };
            let candidate = parent_resolved.join(name);
            if candidate.starts_with(&sandbox.root)
                && !sandbox.is_protected_db_path(&candidate)
                && fs::symlink_metadata(&candidate).is_ok_and(|m| m.file_type().is_symlink())
            {
                return Ok(candidate);
            }
        }
    }
    sandbox.resolve_path(cwd, raw)
}

pub fn run_find(
    args: &[String],
    cwd: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
) -> (i32, String, String) {
    let mut sink = BoundedStringSink::default_bounded();
    let (code, err) = run_find_to_sink(args, cwd, sandbox, interrupt_flag, &mut sink);
    (code, sink.take_string(), err)
}

pub fn run_find_to_sink(
    args: &[String],
    cwd: &Path,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
    out: &mut dyn OutputSink,
) -> (i32, String) {
    let mut roots = Vec::new();
    let mut expr_start = 0usize;
    while expr_start < args.len() {
        let arg = args[expr_start].as_str();
        if arg == "!" || arg == "(" || arg.starts_with('-') {
            break;
        }
        roots.push(arg.to_string());
        expr_start += 1;
    }

    if roots.is_empty() {
        roots.push(".".to_string());
    }

    let expr_tokens = &args[expr_start..];
    let (expr, maxdepth, mindepth, depth_first) = if expr_tokens.is_empty() {
        (FindExpr::True, None, None, false)
    } else {
        let mut parser = FindParser {
            tokens: expr_tokens,
            pos: 0,
            maxdepth: None,
            mindepth: None,
            depth_first: false,
        };
        let parsed = match parser.parse_or(0) {
            Ok(e) => e,
            Err(err) => return (1, err),
        };
        if parser.pos < parser.tokens.len() {
            return (
                1,
                format!("find: unexpected token `{}'\n", parser.tokens[parser.pos]),
            );
        }
        (parsed, parser.maxdepth, parser.mindepth, parser.depth_first)
    };

    let has_delete = expr.has_delete();
    let post_order = depth_first || has_delete;
    let implicit_print = !expr.has_explicit_output_or_delete();

    let mut err_out = String::new();
    let mut exit_code = 0;

    for raw in roots {
        let resolved = match resolve_find_root(cwd, &raw, sandbox) {
            Ok(p) => p,
            Err(err) => {
                err_out.push_str(&format!("find: {err}\n"));
                exit_code = 1;
                continue;
            }
        };
        if fs::symlink_metadata(&resolved).is_err() {
            err_out.push_str(&format!("find: '{raw}': No such file or directory\n"));
            exit_code = 1;
            continue;
        }
        let ctx = FindWalkCfg {
            maxdepth,
            mindepth: mindepth.unwrap_or(0),
            post_order,
            has_delete,
            implicit_print,
            expr: &expr,
            sandbox,
            interrupt_flag,
        };
        match find_walk(
            &resolved,
            Path::new(&raw),
            0,
            &ctx,
            out,
            &mut err_out,
            &mut exit_code,
        ) {
            Ok(()) => {}
            Err(SinkError::Interrupted) => return (130, "Interrupted\n".to_string()),
            Err(SinkError::BrokenPipe) => return (141, err_out),
            Err(SinkError::LimitReached {
                bytes_cap,
                lines_cap,
            }) => {
                err_out.push_str(&format!(
                    "find: output truncated at {bytes_cap} bytes / {lines_cap} lines (narrow your path, use -maxdepth, or pipe to head)\n"
                ));
                return (1, err_out);
            }
        }
    }

    (exit_code, err_out)
}

struct FindWalkCfg<'a> {
    maxdepth: Option<usize>,
    mindepth: usize,
    post_order: bool,
    has_delete: bool,
    implicit_print: bool,
    expr: &'a FindExpr,
    sandbox: &'a SandboxPolicy,
    interrupt_flag: &'a AtomicBool,
}

fn is_git_path(path: &Path) -> bool {
    path.components().any(|c| {
        c.as_os_str()
            .to_string_lossy()
            .eq_ignore_ascii_case(".git")
    })
}

#[allow(clippy::too_many_arguments)]
fn eval_find_expr(
    expr: &FindExpr,
    real_path: &Path,
    display_path: &Path,
    meta: &fs::Metadata,
    sandbox: &SandboxPolicy,
    pruned: &mut bool,
    out: &mut dyn OutputSink,
    err_out: &mut String,
    exit_code: &mut i32,
) -> Result<bool, SinkError> {
    let ft = meta.file_type();
    Ok(match expr {
        FindExpr::True => true,
        FindExpr::Not(inner) => !eval_find_expr(
            inner,
            real_path,
            display_path,
            meta,
            sandbox,
            pruned,
            out,
            err_out,
            exit_code,
        )?,
        FindExpr::And(a, b) => {
            eval_find_expr(
                a,
                real_path,
                display_path,
                meta,
                sandbox,
                pruned,
                out,
                err_out,
                exit_code,
            )? && eval_find_expr(
                b,
                real_path,
                display_path,
                meta,
                sandbox,
                pruned,
                out,
                err_out,
                exit_code,
            )?
        }
        FindExpr::Or(a, b) => {
            eval_find_expr(
                a,
                real_path,
                display_path,
                meta,
                sandbox,
                pruned,
                out,
                err_out,
                exit_code,
            )? || eval_find_expr(
                b,
                real_path,
                display_path,
                meta,
                sandbox,
                pruned,
                out,
                err_out,
                exit_code,
            )?
        }
        FindExpr::Name { pat, ci } => {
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
        FindExpr::Path { pat, ci } => {
            let p_str = display_path.to_string_lossy().replace('\\', "/");
            if *ci {
                glob_match(&pat.to_lowercase(), &p_str.to_lowercase())
            } else {
                glob_match(pat, &p_str)
            }
        }
        FindExpr::Type(t) => match t {
            'f' => ft.is_file(),
            'd' => ft.is_dir(),
            'l' => ft.is_symlink(),
            _ => false,
        },
        FindExpr::Empty => {
            if ft.is_dir() {
                fs::read_dir(real_path)
                    .map(|mut rd| rd.next().is_none())
                    .unwrap_or(false)
            } else if ft.is_file() {
                meta.len() == 0
            } else {
                false
            }
        }
        FindExpr::Size(spec) => {
            let actual_units = if spec.unit == 1 {
                meta.len()
            } else {
                meta.len().div_ceil(spec.unit)
            };
            match spec.cmp {
                CmpKind::Lt => actual_units < spec.count,
                CmpKind::Eq => actual_units == spec.count,
                CmpKind::Gt => actual_units > spec.count,
            }
        }
        FindExpr::Mtime(spec) => {
            let Ok(mtime) = meta.modified() else {
                return Ok(false);
            };
            let age_days = SystemTime::now()
                .duration_since(mtime)
                .unwrap_or(Duration::ZERO)
                .as_secs()
                / 86_400;
            match spec.cmp {
                CmpKind::Lt => age_days < spec.days,
                CmpKind::Eq => age_days == spec.days,
                CmpKind::Gt => age_days > spec.days,
            }
        }
        FindExpr::Prune => {
            *pruned = true;
            true
        }
        FindExpr::Print { nul } => {
            let s = display_path.to_string_lossy();
            if *nul {
                out.write_str(&format!("{s}\0"))?;
            } else {
                out.write_line(&s)?;
            }
            true
        }
        FindExpr::Delete => {
            if real_path == sandbox.root {
                err_out.push_str("find: refusing to delete sandbox root directory\n");
                *exit_code = 1;
                return Ok(false);
            }
            if !real_path.starts_with(&sandbox.root) || sandbox.is_protected_db_path(real_path) {
                err_out.push_str(&format!(
                    "find: refusing to delete protected path '{}'\n",
                    display_path.display()
                ));
                *exit_code = 1;
                return Ok(false);
            }
            if sandbox.is_protected_git_hooks_path(real_path) {
                err_out.push_str("find: Access denied: writing to .git/hooks is prohibited\n");
                *exit_code = 1;
                return Ok(false);
            }
            if is_git_path(real_path.strip_prefix(&sandbox.root).unwrap_or(real_path))
                || is_git_path(display_path)
            {
                err_out.push_str(&format!(
                    "find: refusing to delete .git path '{}'\n",
                    display_path.display()
                ));
                *exit_code = 1;
                return Ok(false);
            }
            let res = if ft.is_symlink() || ft.is_file() {
                fs::remove_file(real_path)
            } else if ft.is_dir() {
                fs::remove_dir(real_path)
            } else {
                fs::remove_file(real_path)
            };
            match res {
                Ok(()) => true,
                Err(e) => {
                    err_out.push_str(&format!(
                        "find: cannot delete '{}': {e}\n",
                        display_path.display()
                    ));
                    *exit_code = 1;
                    false
                }
            }
        }
    })
}

fn find_walk(
    real_path: &Path,
    display_path: &Path,
    depth: usize,
    cfg: &FindWalkCfg<'_>,
    out: &mut dyn OutputSink,
    err_out: &mut String,
    exit_code: &mut i32,
) -> Result<(), SinkError> {
    if cfg.interrupt_flag.load(Ordering::SeqCst) {
        return Err(SinkError::Interrupted);
    }
    if out.is_broken() {
        return Err(SinkError::BrokenPipe);
    }
    if !real_path.starts_with(&cfg.sandbox.root) || cfg.sandbox.is_protected_db_path(real_path) {
        return Ok(());
    }

    let Ok(meta) = fs::symlink_metadata(real_path) else {
        return Ok(());
    };
    let ft = meta.file_type();
    // Never descend into symlinks; only descend into real directories.
    let can_descend = !ft.is_symlink()
        && ft.is_dir()
        && cfg.maxdepth.is_none_or(|m| depth < m)
        && !(cfg.has_delete
            && (is_git_path(
                real_path
                    .strip_prefix(&cfg.sandbox.root)
                    .unwrap_or(real_path),
            ) || is_git_path(display_path)));

    let mut pruned = false;

    if !cfg.post_order && depth >= cfg.mindepth {
        let matched = eval_find_expr(
            cfg.expr,
            real_path,
            display_path,
            &meta,
            cfg.sandbox,
            &mut pruned,
            out,
            err_out,
            exit_code,
        )?;
        if matched && cfg.implicit_print {
            out.write_line(&display_path.to_string_lossy())?;
        }
    }

    if can_descend && !pruned {
        if let Ok(entries) = fs::read_dir(real_path) {
            let mut sorted: Vec<_> = entries.filter_map(Result::ok).collect();
            sorted.sort_by_key(|e| e.file_name());
            for entry in sorted {
                let child_real = entry.path();
                if !child_real.starts_with(&cfg.sandbox.root)
                    || cfg.sandbox.is_protected_db_path(&child_real)
                {
                    continue;
                }
                let child_disp = display_path.join(entry.file_name());
                find_walk(
                    &child_real,
                    &child_disp,
                    depth + 1,
                    cfg,
                    out,
                    err_out,
                    exit_code,
                )?;
            }
        }
    }

    if cfg.post_order && depth >= cfg.mindepth {
        let matched = eval_find_expr(
            cfg.expr,
            real_path,
            display_path,
            &meta,
            cfg.sandbox,
            &mut pruned,
            out,
            err_out,
            exit_code,
        )?;
        if matched && cfg.implicit_print {
            out.write_line(&display_path.to_string_lossy())?;
        }
    }

    Ok(())
}
