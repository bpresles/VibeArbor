//! Jetsam-safe streaming output sinks, budgets, and bounded file readers.

use std::collections::VecDeque;
use std::fs::{self, File};
use std::io::{self, BufRead, BufReader, Chain, Cursor, Read};
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};

pub const MAX_OUTPUT_BYTES: usize = 1024 * 1024;
pub const MAX_OUTPUT_LINES: usize = 10_000;
pub const MAX_LINE_BYTES: usize = 64 * 1024;
pub const MAX_SEARCH_FILE_BYTES: u64 = 16 * 1024 * 1024;
pub const MAX_READ_FILE_BYTES: u64 = 8 * 1024 * 1024;
pub const MAX_PATTERN_FILE_BYTES: u64 = 1024 * 1024;
pub const MAX_PAGER_BYTES: usize = 2 * 1024 * 1024;
pub const MAX_JQ_OUTPUT_BYTES: usize = 2 * 1024 * 1024;

const BINARY_PEEK_BYTES: usize = 8192;
const STREAM_BUF_BYTES: usize = 64 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SinkError {
    Interrupted,
    BrokenPipe,
    LimitReached { bytes_cap: usize, lines_cap: usize },
}

/// Returns the largest byte index `<= index` that lies on a UTF-8 char boundary of `s`.
pub fn floor_char_boundary(s: &str, index: usize) -> usize {
    if index >= s.len() {
        return s.len();
    }
    let mut i = index;
    while i > 0 && !s.is_char_boundary(i) {
        i -= 1;
    }
    i
}

/// Truncates `s` to at most `max_bytes` on a UTF-8 char boundary.
#[allow(dead_code)]
pub fn truncate_str_to_budget(s: &str, max_bytes: usize) -> (&str, bool) {
    if s.len() <= max_bytes {
        (s, false)
    } else {
        (&s[..floor_char_boundary(s, max_bytes)], true)
    }
}

/// Trims an incomplete trailing UTF-8 sequence (at most 3 bytes) when a buffer was cut mid-codepoint.
pub fn trim_incomplete_utf8_tail(bytes: &[u8]) -> &[u8] {
    let mut end = bytes.len();
    let min_end = end.saturating_sub(3);
    while end > min_end && (bytes[end - 1] & 0xC0) == 0x80 {
        end -= 1;
    }
    if end > 0 && end > min_end {
        let lead = bytes[end - 1];
        let expected_len = if lead & 0x80 == 0 {
            1
        } else if lead & 0xE0 == 0xC0 {
            2
        } else if lead & 0xF0 == 0xE0 {
            3
        } else if lead & 0xF8 == 0xF0 {
            4
        } else {
            // Unexpected continuation/invalid byte; fall back to original slice for lossy decoding.
            return bytes;
        };
        let actual_len = bytes.len() - (end - 1);
        if actual_len < expected_len {
            return &bytes[..end - 1];
        }
    }
    bytes
}

/// Tracks remaining bytes/lines across a command or script with optional interrupt checking.
#[allow(dead_code)]
pub struct OutputBudget<'a> {
    pub max_bytes: usize,
    pub max_lines: usize,
    pub bytes_used: usize,
    pub lines_used: usize,
    pub truncated: bool,
    pub interrupt_flag: Option<&'a AtomicBool>,
}

#[allow(dead_code)]
impl<'a> OutputBudget<'a> {
    pub fn new(max_bytes: usize, max_lines: usize) -> Self {
        Self {
            max_bytes,
            max_lines,
            bytes_used: 0,
            lines_used: 0,
            truncated: false,
            interrupt_flag: None,
        }
    }

    pub fn with_interrupt(
        max_bytes: usize,
        max_lines: usize,
        interrupt_flag: &'a AtomicBool,
    ) -> Self {
        Self {
            max_bytes,
            max_lines,
            bytes_used: 0,
            lines_used: 0,
            truncated: false,
            interrupt_flag: Some(interrupt_flag),
        }
    }

    pub fn check_interrupt(&self) -> Result<(), SinkError> {
        if self
            .interrupt_flag
            .is_some_and(|f| f.load(Ordering::SeqCst))
        {
            Err(SinkError::Interrupted)
        } else {
            Ok(())
        }
    }

    pub fn remaining_bytes(&self) -> usize {
        self.max_bytes.saturating_sub(self.bytes_used)
    }

    pub fn remaining_lines(&self) -> usize {
        self.max_lines.saturating_sub(self.lines_used)
    }

    pub fn limit_error(&self) -> SinkError {
        SinkError::LimitReached {
            bytes_cap: self.max_bytes,
            lines_cap: self.max_lines,
        }
    }
}

pub trait OutputSink {
    fn write_str(&mut self, s: &str) -> Result<(), SinkError>;
    fn write_line(&mut self, line: &str) -> Result<(), SinkError>;
    fn write_bytes(&mut self, data: &[u8]) -> Result<(), SinkError>;
    fn is_broken(&self) -> bool;
}

/// Sink collecting UTF-8 output up to `max_bytes` and `max_lines`.
pub struct BoundedStringSink {
    buf: String,
    budget: OutputBudget<'static>,
}

impl BoundedStringSink {
    pub fn new(max_bytes: usize, max_lines: usize) -> Self {
        Self {
            buf: String::new(),
            budget: OutputBudget::new(max_bytes, max_lines),
        }
    }

    pub fn default_bounded() -> Self {
        Self::new(MAX_OUTPUT_BYTES, MAX_OUTPUT_LINES)
    }

    pub fn bytes_bounded(max_bytes: usize) -> Self {
        Self::new(max_bytes, usize::MAX)
    }

    pub fn take_string(self) -> String {
        self.buf
    }

    #[allow(dead_code)]
    pub fn as_str(&self) -> &str {
        &self.buf
    }

    #[allow(dead_code)]
    pub fn is_truncated(&self) -> bool {
        self.budget.truncated
    }

    #[allow(dead_code)]
    pub fn bytes_len(&self) -> usize {
        self.buf.len()
    }

    #[allow(dead_code)]
    pub fn lines_len(&self) -> usize {
        self.budget.lines_used
    }

    pub fn limit_warning(&self, cmd: &str) -> String {
        if cmd == "grep" || cmd == "rg" {
            format!(
                "{cmd}: output truncated at {} bytes / {} lines (narrow your search, use rg, --exclude-dir=node_modules, --exclude='*.map', or pipe to head)\n",
                self.budget.max_bytes, self.budget.max_lines
            )
        } else if self.budget.max_lines < usize::MAX {
            format!(
                "{cmd}: output truncated at {} bytes / {} lines\n",
                self.budget.max_bytes, self.budget.max_lines
            )
        } else {
            format!(
                "{cmd}: output truncated at {} bytes\n",
                self.budget.max_bytes
            )
        }
    }

    fn push_chunk_bytes_bounded(&mut self, s: &str) -> Result<(), SinkError> {
        let avail = self.budget.remaining_bytes();
        if s.len() <= avail {
            self.buf.push_str(s);
            self.budget.bytes_used = self.buf.len();
            Ok(())
        } else {
            let cut = floor_char_boundary(s, avail);
            if cut > 0 {
                self.buf.push_str(&s[..cut]);
                self.budget.bytes_used = self.buf.len();
            }
            self.budget.truncated = true;
            Err(self.budget.limit_error())
        }
    }
}

impl OutputSink for BoundedStringSink {
    fn write_str(&mut self, s: &str) -> Result<(), SinkError> {
        if self.budget.truncated {
            return Err(self.budget.limit_error());
        }
        if s.is_empty() {
            return Ok(());
        }
        if self.budget.max_lines == usize::MAX {
            return self.push_chunk_bytes_bounded(s);
        }

        for chunk in s.split_inclusive('\n') {
            if self.budget.lines_used >= self.budget.max_lines {
                self.budget.truncated = true;
                return Err(self.budget.limit_error());
            }
            let has_nl = chunk.ends_with('\n');
            self.push_chunk_bytes_bounded(chunk)?;
            if has_nl {
                self.budget.lines_used += 1;
            }
        }
        Ok(())
    }

    fn write_line(&mut self, line: &str) -> Result<(), SinkError> {
        if self.budget.truncated {
            return Err(self.budget.limit_error());
        }
        if self.budget.max_lines != usize::MAX && self.budget.lines_used >= self.budget.max_lines {
            self.budget.truncated = true;
            return Err(self.budget.limit_error());
        }
        let avail = self.budget.remaining_bytes();
        let needed = line.len().saturating_add(1);
        if needed <= avail {
            self.buf.push_str(line);
            self.buf.push('\n');
            self.budget.bytes_used = self.buf.len();
            if self.budget.max_lines != usize::MAX {
                self.budget.lines_used += 1;
            }
            Ok(())
        } else {
            let cut = floor_char_boundary(line, avail);
            if cut > 0 {
                self.buf.push_str(&line[..cut]);
                self.budget.bytes_used = self.buf.len();
            }
            self.budget.truncated = true;
            Err(self.budget.limit_error())
        }
    }

    fn write_bytes(&mut self, data: &[u8]) -> Result<(), SinkError> {
        if data.is_empty() {
            if self.budget.truncated {
                return Err(self.budget.limit_error());
            }
            return Ok(());
        }
        let text = String::from_utf8_lossy(data);
        self.write_str(&text)
    }

    fn is_broken(&self) -> bool {
        self.budget.truncated
    }
}

/// Sink retaining up to `max_lines` lines (and bounded by `MAX_OUTPUT_BYTES`), triggering `BrokenPipe`
/// immediately once the `max_lines`-th line completes.
pub struct HeadLinesSink {
    buf: String,
    max_lines: usize,
    max_bytes: usize,
    lines_collected: usize,
    broken: bool,
    limit_hit: bool,
}

impl HeadLinesSink {
    pub fn new(max_lines: usize) -> Self {
        Self::with_byte_cap(max_lines, MAX_OUTPUT_BYTES)
    }

    pub fn with_byte_cap(max_lines: usize, max_bytes: usize) -> Self {
        Self {
            buf: String::new(),
            max_lines,
            max_bytes,
            lines_collected: 0,
            broken: max_lines == 0,
            limit_hit: false,
        }
    }

    pub fn take_string(self) -> String {
        self.buf
    }

    pub fn is_limit_hit(&self) -> bool {
        self.limit_hit
    }

    fn push_bounded(&mut self, s: &str) -> Result<(), SinkError> {
        let avail = self.max_bytes.saturating_sub(self.buf.len());
        if s.len() <= avail {
            self.buf.push_str(s);
            Ok(())
        } else {
            let cut = floor_char_boundary(s, avail);
            if cut > 0 {
                self.buf.push_str(&s[..cut]);
            }
            self.limit_hit = true;
            Err(SinkError::LimitReached {
                bytes_cap: self.max_bytes,
                lines_cap: self.max_lines,
            })
        }
    }
}

impl OutputSink for HeadLinesSink {
    fn write_str(&mut self, s: &str) -> Result<(), SinkError> {
        if self.limit_hit {
            return Err(SinkError::LimitReached {
                bytes_cap: self.max_bytes,
                lines_cap: self.max_lines,
            });
        }
        if self.broken {
            return Err(SinkError::BrokenPipe);
        }
        if s.is_empty() {
            return Ok(());
        }
        for chunk in s.split_inclusive('\n') {
            if self.lines_collected >= self.max_lines {
                self.broken = true;
                return Err(SinkError::BrokenPipe);
            }
            self.push_bounded(chunk)?;
            if chunk.ends_with('\n') {
                self.lines_collected += 1;
                if self.lines_collected >= self.max_lines {
                    self.broken = true;
                    return Err(SinkError::BrokenPipe);
                }
            }
        }
        Ok(())
    }

    fn write_line(&mut self, line: &str) -> Result<(), SinkError> {
        if self.limit_hit {
            return Err(SinkError::LimitReached {
                bytes_cap: self.max_bytes,
                lines_cap: self.max_lines,
            });
        }
        if self.broken {
            return Err(SinkError::BrokenPipe);
        }
        let avail = self.max_bytes.saturating_sub(self.buf.len());
        if line.len().saturating_add(1) <= avail {
            self.buf.push_str(line);
            self.buf.push('\n');
        } else {
            let cut = floor_char_boundary(line, avail);
            if cut > 0 {
                self.buf.push_str(&line[..cut]);
            }
            self.limit_hit = true;
            return Err(SinkError::LimitReached {
                bytes_cap: self.max_bytes,
                lines_cap: self.max_lines,
            });
        }
        self.lines_collected += 1;
        if self.lines_collected >= self.max_lines {
            self.broken = true;
            return Err(SinkError::BrokenPipe);
        }
        Ok(())
    }

    fn write_bytes(&mut self, data: &[u8]) -> Result<(), SinkError> {
        if self.broken {
            return Err(SinkError::BrokenPipe);
        }
        if data.is_empty() {
            return Ok(());
        }
        let text = String::from_utf8_lossy(data);
        self.write_str(&text)
    }

    fn is_broken(&self) -> bool {
        self.broken || self.limit_hit
    }
}

/// Sink retaining up to `n` bytes (capped at `MAX_OUTPUT_BYTES`), triggering `BrokenPipe` immediately
/// once `n` bytes have been collected.
pub struct HeadBytesSink {
    buf: Vec<u8>,
    target_bytes: usize,
    effective_cap: usize,
    broken: bool,
    limit_hit: bool,
}

impl HeadBytesSink {
    pub fn new(target_bytes: u64) -> Self {
        let clamped_target = usize::try_from(target_bytes).unwrap_or(usize::MAX);
        let effective_cap = clamped_target.min(MAX_OUTPUT_BYTES);
        Self {
            buf: Vec::with_capacity(effective_cap.min(STREAM_BUF_BYTES)),
            target_bytes: clamped_target,
            effective_cap,
            broken: clamped_target == 0,
            limit_hit: false,
        }
    }

    pub fn take_string(self) -> String {
        String::from_utf8_lossy(&self.buf).into_owned()
    }

    pub fn is_limit_hit(&self) -> bool {
        self.limit_hit
    }
}

impl OutputSink for HeadBytesSink {
    fn write_str(&mut self, s: &str) -> Result<(), SinkError> {
        self.write_bytes(s.as_bytes())
    }

    fn write_line(&mut self, line: &str) -> Result<(), SinkError> {
        self.write_bytes(line.as_bytes())?;
        self.write_bytes(b"\n")
    }

    fn write_bytes(&mut self, data: &[u8]) -> Result<(), SinkError> {
        if self.limit_hit {
            return Err(SinkError::LimitReached {
                bytes_cap: MAX_OUTPUT_BYTES,
                lines_cap: usize::MAX,
            });
        }
        if self.broken {
            return Err(SinkError::BrokenPipe);
        }
        if data.is_empty() {
            return Ok(());
        }
        let avail = self.effective_cap.saturating_sub(self.buf.len());
        let take = data.len().min(avail);
        self.buf.extend_from_slice(&data[..take]);
        if self.buf.len() >= self.effective_cap {
            if self.target_bytes > MAX_OUTPUT_BYTES {
                self.limit_hit = true;
                return Err(SinkError::LimitReached {
                    bytes_cap: MAX_OUTPUT_BYTES,
                    lines_cap: usize::MAX,
                });
            }
            self.broken = true;
            return Err(SinkError::BrokenPipe);
        }
        Ok(())
    }

    fn is_broken(&self) -> bool {
        self.broken || self.limit_hit
    }
}

/// Bounded ring buffer of lines for `tail -n`, capped by both `max_lines` and `MAX_OUTPUT_BYTES`.
pub struct TailLinesSink {
    lines: VecDeque<String>,
    partial: String,
    partial_truncated: bool,
    total_bytes: usize,
    max_lines: usize,
    max_bytes: usize,
}

impl TailLinesSink {
    pub fn new(max_lines: usize) -> Self {
        Self::with_byte_cap(max_lines, MAX_OUTPUT_BYTES)
    }

    pub fn with_byte_cap(max_lines: usize, max_bytes: usize) -> Self {
        Self {
            lines: VecDeque::with_capacity(max_lines.min(1024)),
            partial: String::new(),
            partial_truncated: false,
            total_bytes: 0,
            max_lines,
            max_bytes,
        }
    }

    fn push_completed_line(&mut self, mut line: String) {
        if self.max_lines == 0 {
            return;
        }
        if line.len() > MAX_LINE_BYTES {
            let cut = floor_char_boundary(&line, MAX_LINE_BYTES.saturating_sub(1));
            line.truncate(cut);
            line.push('\n');
        }
        self.total_bytes = self.total_bytes.saturating_add(line.len());
        self.lines.push_back(line);
        while self.lines.len() > self.max_lines
            || (self.total_bytes > self.max_bytes && self.lines.len() > 1)
        {
            if let Some(evicted) = self.lines.pop_front() {
                self.total_bytes = self.total_bytes.saturating_sub(evicted.len());
            } else {
                break;
            }
        }
        if self.total_bytes > self.max_bytes {
            if let Some(only) = self.lines.back_mut() {
                let cut = floor_char_boundary(only, self.max_bytes);
                only.truncate(cut);
                self.total_bytes = only.len();
            }
        }
    }

    pub fn finish(mut self) -> String {
        if self.max_lines == 0 {
            return String::new();
        }
        if !self.partial.is_empty() {
            let rem = std::mem::take(&mut self.partial);
            self.push_completed_line(rem);
        }
        let mut out = String::with_capacity(self.total_bytes);
        for line in self.lines {
            out.push_str(&line);
        }
        out
    }
}

impl OutputSink for TailLinesSink {
    fn write_str(&mut self, s: &str) -> Result<(), SinkError> {
        if self.max_lines == 0 || s.is_empty() {
            return Ok(());
        }
        for chunk in s.split_inclusive('\n') {
            if !self.partial_truncated {
                let avail = MAX_LINE_BYTES.saturating_sub(self.partial.len());
                if chunk.len() <= avail {
                    self.partial.push_str(chunk);
                } else {
                    let cut = floor_char_boundary(chunk, avail);
                    if cut > 0 {
                        self.partial.push_str(&chunk[..cut]);
                    }
                    self.partial_truncated = true;
                }
            }
            if chunk.ends_with('\n') {
                if (self.partial_truncated || !self.partial.ends_with('\n'))
                    && self.partial.len() >= MAX_LINE_BYTES
                {
                    let cut = floor_char_boundary(&self.partial, MAX_LINE_BYTES.saturating_sub(1));
                    self.partial.truncate(cut);
                }
                if !self.partial.ends_with('\n') {
                    self.partial.push('\n');
                }
                self.partial_truncated = false;
                let completed = std::mem::take(&mut self.partial);
                self.push_completed_line(completed);
            }
        }
        Ok(())
    }

    fn write_line(&mut self, line: &str) -> Result<(), SinkError> {
        if self.max_lines == 0 {
            return Ok(());
        }
        if self.partial.is_empty() {
            let mut full = if line.len() >= MAX_LINE_BYTES {
                let cut = floor_char_boundary(line, MAX_LINE_BYTES.saturating_sub(1));
                line[..cut].to_string()
            } else {
                line.to_string()
            };
            full.push('\n');
            self.push_completed_line(full);
            Ok(())
        } else {
            self.write_str(line)?;
            self.write_str("\n")
        }
    }

    fn write_bytes(&mut self, data: &[u8]) -> Result<(), SinkError> {
        if self.max_lines == 0 || data.is_empty() {
            return Ok(());
        }
        let text = String::from_utf8_lossy(data);
        self.write_str(&text)
    }

    fn is_broken(&self) -> bool {
        false
    }
}

/// Bounded ring buffer of bytes for `tail -c`, capped at `min(N, MAX_OUTPUT_BYTES)`.
pub struct TailBytesSink {
    buf: VecDeque<u8>,
    cap: usize,
}

impl TailBytesSink {
    pub fn new(target_bytes: u64) -> Self {
        let cap = usize::try_from(target_bytes)
            .unwrap_or(usize::MAX)
            .min(MAX_OUTPUT_BYTES);
        Self {
            buf: VecDeque::with_capacity(cap.min(STREAM_BUF_BYTES)),
            cap,
        }
    }

    pub fn finish(self) -> String {
        let bytes: Vec<u8> = self.buf.into_iter().collect();
        String::from_utf8_lossy(&bytes).into_owned()
    }
}

impl OutputSink for TailBytesSink {
    fn write_str(&mut self, s: &str) -> Result<(), SinkError> {
        self.write_bytes(s.as_bytes())
    }

    fn write_line(&mut self, line: &str) -> Result<(), SinkError> {
        self.write_bytes(line.as_bytes())?;
        self.write_bytes(b"\n")
    }

    fn write_bytes(&mut self, data: &[u8]) -> Result<(), SinkError> {
        if self.cap == 0 || data.is_empty() {
            return Ok(());
        }
        if data.len() >= self.cap {
            self.buf.clear();
            self.buf.extend(&data[data.len() - self.cap..]);
            return Ok(());
        }
        let needed = self.buf.len() + data.len();
        if needed > self.cap {
            let drop_count = needed - self.cap;
            for _ in 0..drop_count {
                self.buf.pop_front();
            }
        }
        self.buf.extend(data);
        Ok(())
    }

    fn is_broken(&self) -> bool {
        false
    }
}

/// O(1)-memory line/word/byte/char counter for `wc`. Does not enforce `MAX_OUTPUT_BYTES`.
#[derive(Default)]
pub struct WcCountingSink {
    pub lines: u64,
    pub words: u64,
    pub bytes: u64,
    pub chars: u64,
    in_word: bool,
    utf8_tail: [u8; 4],
    utf8_tail_len: usize,
}

impl WcCountingSink {
    pub fn new() -> Self {
        Self::default()
    }

    fn count_char(&mut self, ch: char) {
        self.chars += 1;
        if ch == '\n' {
            self.lines += 1;
        }
        if ch.is_whitespace() {
            self.in_word = false;
        } else if !self.in_word {
            self.in_word = true;
            self.words += 1;
        }
    }

    fn flush_invalid_tail(&mut self) {
        if self.utf8_tail_len > 0 {
            self.chars += self.utf8_tail_len as u64;
            // Non-ASCII invalid bytes are non-whitespace.
            if !self.in_word {
                self.in_word = true;
                self.words += 1;
            }
            self.utf8_tail_len = 0;
        }
    }

    pub fn finish(&mut self) {
        self.flush_invalid_tail();
    }
}

impl OutputSink for WcCountingSink {
    fn write_str(&mut self, s: &str) -> Result<(), SinkError> {
        self.flush_invalid_tail();
        self.bytes += s.len() as u64;
        if s.is_ascii() {
            for &b in s.as_bytes() {
                self.chars += 1;
                if b == b'\n' {
                    self.lines += 1;
                }
                if b.is_ascii_whitespace() {
                    self.in_word = false;
                } else if !self.in_word {
                    self.in_word = true;
                    self.words += 1;
                }
            }
            return Ok(());
        }
        for ch in s.chars() {
            self.count_char(ch);
        }
        Ok(())
    }

    fn write_line(&mut self, line: &str) -> Result<(), SinkError> {
        self.write_str(line)?;
        self.write_str("\n")
    }

    fn write_bytes(&mut self, data: &[u8]) -> Result<(), SinkError> {
        if data.is_empty() {
            return Ok(());
        }
        self.bytes += data.len() as u64;
        if self.utf8_tail_len == 0 && data.is_ascii() {
            for &b in data {
                self.chars += 1;
                if b == b'\n' {
                    self.lines += 1;
                }
                if b.is_ascii_whitespace() {
                    self.in_word = false;
                } else if !self.in_word {
                    self.in_word = true;
                    self.words += 1;
                }
            }
            return Ok(());
        }

        let mut idx = 0usize;
        if self.utf8_tail_len > 0 {
            while self.utf8_tail_len < 4 && idx < data.len() {
                self.utf8_tail[self.utf8_tail_len] = data[idx];
                self.utf8_tail_len += 1;
                idx += 1;
                let tail_buf = self.utf8_tail;
                let slice = &tail_buf[..self.utf8_tail_len];
                match std::str::from_utf8(slice) {
                    Ok(valid) => {
                        for ch in valid.chars() {
                            self.count_char(ch);
                        }
                        self.utf8_tail_len = 0;
                        break;
                    }
                    Err(e) if e.error_len().is_none() => {
                        let valid_up_to = e.valid_up_to();
                        if valid_up_to > 0 {
                            if let Ok(valid) = std::str::from_utf8(&slice[..valid_up_to]) {
                                for ch in valid.chars() {
                                    self.count_char(ch);
                                }
                            }
                            let rem = self.utf8_tail_len - valid_up_to;
                            self.utf8_tail[..rem]
                                .copy_from_slice(&tail_buf[valid_up_to..self.utf8_tail_len]);
                            self.utf8_tail_len = rem;
                        }
                    }
                    Err(e) => {
                        let valid_up_to = e.valid_up_to();
                        if valid_up_to > 0 {
                            if let Ok(valid) = std::str::from_utf8(&slice[..valid_up_to]) {
                                for ch in valid.chars() {
                                    self.count_char(ch);
                                }
                            }
                        }
                        let bad_len = e.error_len().unwrap_or(1);
                        self.chars += bad_len as u64;
                        if !self.in_word {
                            self.in_word = true;
                            self.words += 1;
                        }
                        let consumed = valid_up_to + bad_len;
                        let rem = self.utf8_tail_len - consumed;
                        self.utf8_tail[..rem].copy_from_slice(&tail_buf[consumed..(rem + consumed)]);
                        self.utf8_tail_len = rem;
                        if self.utf8_tail_len == 0 {
                            break;
                        }
                    }
                }
            }
        }

        let mut rest = &data[idx..];
        while !rest.is_empty() {
            match std::str::from_utf8(rest) {
                Ok(valid) => {
                    for ch in valid.chars() {
                        self.count_char(ch);
                    }
                    break;
                }
                Err(e) => {
                    let valid_up_to = e.valid_up_to();
                    if valid_up_to > 0 {
                        if let Ok(valid) = std::str::from_utf8(&rest[..valid_up_to]) {
                            for ch in valid.chars() {
                                self.count_char(ch);
                            }
                        }
                    }
                    match e.error_len() {
                        None => {
                            let rem = &rest[valid_up_to..];
                            let copy_len = rem.len().min(4);
                            self.utf8_tail[..copy_len].copy_from_slice(&rem[..copy_len]);
                            self.utf8_tail_len = copy_len;
                            break;
                        }
                        Some(bad_len) => {
                            self.chars += bad_len as u64;
                            if !self.in_word {
                                self.in_word = true;
                                self.words += 1;
                            }
                            rest = &rest[valid_up_to + bad_len..];
                        }
                    }
                }
            }
        }
        Ok(())
    }

    fn is_broken(&self) -> bool {
        false
    }
}

/// Sink that triggers `BrokenPipe` on the first non-empty write/match.
#[allow(dead_code)]
#[derive(Default)]
pub struct QuietSink {
    pub matched: bool,
}

#[allow(dead_code)]
impl QuietSink {
    pub fn new() -> Self {
        Self::default()
    }
}

impl OutputSink for QuietSink {
    fn write_str(&mut self, s: &str) -> Result<(), SinkError> {
        if !s.is_empty() {
            self.matched = true;
            return Err(SinkError::BrokenPipe);
        }
        Ok(())
    }

    fn write_line(&mut self, _line: &str) -> Result<(), SinkError> {
        self.matched = true;
        Err(SinkError::BrokenPipe)
    }

    fn write_bytes(&mut self, data: &[u8]) -> Result<(), SinkError> {
        if !data.is_empty() {
            self.matched = true;
            return Err(SinkError::BrokenPipe);
        }
        Ok(())
    }

    fn is_broken(&self) -> bool {
        self.matched
    }
}

/// Sink that discards all writes without allocating.
#[allow(dead_code)]
#[derive(Default)]
pub struct DevNullSink;

impl OutputSink for DevNullSink {
    fn write_str(&mut self, _s: &str) -> Result<(), SinkError> {
        Ok(())
    }

    fn write_line(&mut self, _line: &str) -> Result<(), SinkError> {
        Ok(())
    }

    fn write_bytes(&mut self, _data: &[u8]) -> Result<(), SinkError> {
        Ok(())
    }

    fn is_broken(&self) -> bool {
        false
    }
}

#[allow(dead_code)]
pub enum TextFileCheck<R> {
    SkippedTooLarge(u64),
    SkippedNonRegular,
    SkippedBinary,
    Reader(R),
}

pub type CheckedTextReader = BufReader<Chain<Cursor<Vec<u8>>, File>>;

/// Opens `path`, skips non-regular files (e.g. FIFOs/sockets/devices) before `open()`, checks size
/// `<= max_file_bytes`, peeks up to 8 KiB for NUL bytes, and returns a buffered streaming reader.
pub fn open_text_file_checked(
    path: &Path,
    max_file_bytes: u64,
) -> io::Result<TextFileCheck<CheckedTextReader>> {
    let meta = fs::metadata(path)?;
    if !meta.is_file() {
        return Ok(TextFileCheck::SkippedNonRegular);
    }
    let meta_len = meta.len();
    if meta_len > max_file_bytes {
        return Ok(TextFileCheck::SkippedTooLarge(meta_len));
    }

    let mut file = File::open(path)?;
    let file_meta_len = file.metadata()?.len();
    if file_meta_len > max_file_bytes {
        return Ok(TextFileCheck::SkippedTooLarge(file_meta_len));
    }

    let mut head = vec![0u8; BINARY_PEEK_BYTES];
    let mut filled = 0usize;
    while filled < BINARY_PEEK_BYTES {
        let n = file.read(&mut head[filled..])?;
        if n == 0 {
            break;
        }
        filled += n;
    }
    head.truncate(filled);

    if head.contains(&0) {
        return Ok(TextFileCheck::SkippedBinary);
    }

    let chained = Cursor::new(head).chain(file);
    Ok(TextFileCheck::Reader(BufReader::with_capacity(
        STREAM_BUF_BYTES,
        chained,
    )))
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct BoundedLineStatus {
    pub eof: bool,
    pub truncated: bool,
    pub had_newline: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LineChunkStatus {
    pub eof: bool,
    pub more_on_line: bool,
    pub had_newline: bool,
}

/// Appends up to `max_new_bytes` of the current `\n`-delimited line into `buf` without draining
/// excess bytes when a line exceeds `max_new_bytes`. Sets `more_on_line = true` if bytes remain
/// before the next `\n` or EOF, and strips trailing `\r` on `\r\n`.
pub fn read_line_chunk_append<R: BufRead>(
    reader: &mut R,
    buf: &mut Vec<u8>,
    max_new_bytes: usize,
) -> io::Result<LineChunkStatus> {
    let start_len = buf.len();
    let mut read_new = 0usize;

    loop {
        let avail = reader.fill_buf()?;
        if avail.is_empty() {
            return Ok(LineChunkStatus {
                eof: buf.len() == start_len,
                more_on_line: false,
                had_newline: false,
            });
        }

        let remaining_cap = max_new_bytes.saturating_sub(read_new);
        if let Some(nl_pos) = avail.iter().position(|&b| b == b'\n') {
            if nl_pos <= remaining_cap {
                buf.extend_from_slice(&avail[..nl_pos]);
                reader.consume(nl_pos + 1);
                if buf.last() == Some(&b'\r') {
                    buf.pop();
                }
                return Ok(LineChunkStatus {
                    eof: false,
                    more_on_line: false,
                    had_newline: true,
                });
            }
            buf.extend_from_slice(&avail[..remaining_cap]);
            reader.consume(remaining_cap);
            return Ok(LineChunkStatus {
                eof: false,
                more_on_line: true,
                had_newline: false,
            });
        }

        if avail.len() < remaining_cap {
            buf.extend_from_slice(avail);
            let n = avail.len();
            read_new += n;
            reader.consume(n);
        } else {
            buf.extend_from_slice(&avail[..remaining_cap]);
            reader.consume(remaining_cap);
            let more = reader.fill_buf()?;
            if more.is_empty() {
                return Ok(LineChunkStatus {
                    eof: false,
                    more_on_line: false,
                    had_newline: false,
                });
            }
            if more[0] == b'\n' {
                reader.consume(1);
                if buf.last() == Some(&b'\r') {
                    buf.pop();
                }
                return Ok(LineChunkStatus {
                    eof: false,
                    more_on_line: false,
                    had_newline: true,
                });
            }
            return Ok(LineChunkStatus {
                eof: false,
                more_on_line: true,
                had_newline: false,
            });
        }
    }
}

/// Drains remaining bytes of the current `\n`-delimited line up to and including `\n` or EOF.
pub fn skip_rest_of_line<R: BufRead>(reader: &mut R) -> io::Result<()> {
    loop {
        let avail = reader.fill_buf()?;
        if avail.is_empty() {
            return Ok(());
        }
        if let Some(nl_pos) = avail.iter().position(|&b| b == b'\n') {
            reader.consume(nl_pos + 1);
            return Ok(());
        }
        let n = avail.len();
        reader.consume(n);
    }
}

/// Reads a single `\n`-delimited line into `buf` capped at `max_bytes`, draining any excess bytes
/// up to `\n` or EOF without additional allocations. Strips trailing `\r` when `\r\n` is read.
pub fn read_bounded_line<R: BufRead>(
    reader: &mut R,
    buf: &mut Vec<u8>,
    max_bytes: usize,
) -> io::Result<BoundedLineStatus> {
    buf.clear();
    loop {
        let avail = reader.fill_buf()?;
        if avail.is_empty() {
            return Ok(BoundedLineStatus {
                eof: buf.is_empty(),
                truncated: false,
                had_newline: false,
            });
        }

        if let Some(nl_pos) = avail.iter().position(|&b| b == b'\n') {
            let remaining_cap = max_bytes.saturating_sub(buf.len());
            if nl_pos <= remaining_cap {
                buf.extend_from_slice(&avail[..nl_pos]);
                reader.consume(nl_pos + 1);
                if buf.last() == Some(&b'\r') {
                    buf.pop();
                }
                return Ok(BoundedLineStatus {
                    eof: false,
                    truncated: false,
                    had_newline: true,
                });
            } else {
                buf.extend_from_slice(&avail[..remaining_cap]);
                reader.consume(nl_pos + 1);
                return Ok(BoundedLineStatus {
                    eof: false,
                    truncated: true,
                    had_newline: true,
                });
            }
        }

        let remaining_cap = max_bytes.saturating_sub(buf.len());
        if avail.len() <= remaining_cap {
            buf.extend_from_slice(avail);
            let n = avail.len();
            reader.consume(n);
        } else {
            buf.extend_from_slice(&avail[..remaining_cap]);
            let n = avail.len();
            reader.consume(n);
            loop {
                let more = reader.fill_buf()?;
                if more.is_empty() {
                    return Ok(BoundedLineStatus {
                        eof: false,
                        truncated: true,
                        had_newline: false,
                    });
                }
                if let Some(nl_pos) = more.iter().position(|&b| b == b'\n') {
                    reader.consume(nl_pos + 1);
                    return Ok(BoundedLineStatus {
                        eof: false,
                        truncated: true,
                        had_newline: true,
                    });
                }
                let m = more.len();
                reader.consume(m);
            }
        }
    }
}

#[allow(dead_code)]
pub enum ReadBoundedError {
    TooLarge(u64),
    IsDirectory,
    Io(io::Error),
}

/// Reads up to `max_bytes` from `path`, failing cleanly if metadata or actual size exceeds `max_bytes`.
pub fn read_file_bounded(path: &Path, max_bytes: u64) -> Result<Vec<u8>, ReadBoundedError> {
    let meta = fs::metadata(path).map_err(ReadBoundedError::Io)?;
    if meta.is_dir() {
        return Err(ReadBoundedError::IsDirectory);
    }
    if !meta.is_file() {
        return Err(ReadBoundedError::Io(io::Error::new(
            io::ErrorKind::InvalidInput,
            "Not a regular file",
        )));
    }
    if meta.len() > max_bytes {
        return Err(ReadBoundedError::TooLarge(meta.len()));
    }
    let file = File::open(path).map_err(ReadBoundedError::Io)?;
    let opened_meta = file.metadata().map_err(ReadBoundedError::Io)?;
    if opened_meta.is_dir() {
        return Err(ReadBoundedError::IsDirectory);
    }
    if !opened_meta.is_file() {
        return Err(ReadBoundedError::Io(io::Error::new(
            io::ErrorKind::InvalidInput,
            "Not a regular file",
        )));
    }
    if opened_meta.len() > max_bytes {
        return Err(ReadBoundedError::TooLarge(opened_meta.len()));
    }
    let cap = usize::try_from(opened_meta.len().min(max_bytes)).unwrap_or(STREAM_BUF_BYTES);
    let mut buf = Vec::with_capacity(cap);
    file.take(max_bytes.saturating_add(1))
        .read_to_end(&mut buf)
        .map_err(ReadBoundedError::Io)?;
    if buf.len() as u64 > max_bytes {
        return Err(ReadBoundedError::TooLarge(buf.len() as u64));
    }
    Ok(buf)
}
