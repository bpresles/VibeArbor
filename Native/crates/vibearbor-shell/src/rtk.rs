//! Pure-Rust RTK (Rust Token Killer) output compressor and stats tracker.
//!
//! Compresses noisy CLI output (git, test runners, package managers, linters,
//! search tools, and generic logs/JSON) before LLM consumption while preserving
//! errors, warnings, file paths, line numbers, and exit meanings.

use std::collections::{BTreeMap, HashMap};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, OnceLock};

use serde_json::{json, Map, Value};

pub const DEFAULT_MAX_CHARS: usize = 24_000;

pub const FAMILIES: [&str; 6] = ["git", "test", "install", "lint", "search", "other"];

static RTK_ENABLED: AtomicBool = AtomicBool::new(true);
static RTK_STATS: OnceLock<Mutex<StatsStore>> = OnceLock::new();

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct CategoryStats {
    pub commands: u64,
    pub raw_chars: u64,
    pub compressed_chars: u64,
    pub estimated_tokens_saved: u64,
}

impl CategoryStats {
    pub fn savings_percent(&self) -> f64 {
        calc_savings_percent(self.raw_chars, self.compressed_chars)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RtkStats {
    pub commands_filtered: u64,
    pub raw_chars: u64,
    pub compressed_chars: u64,
    pub estimated_tokens_saved: u64,
    pub categories: BTreeMap<String, CategoryStats>,
}

impl Default for RtkStats {
    fn default() -> Self {
        Self::new()
    }
}

impl RtkStats {
    pub fn new() -> Self {
        let mut categories = BTreeMap::new();
        for family in FAMILIES {
            categories.insert(family.to_string(), CategoryStats::default());
        }
        Self {
            commands_filtered: 0,
            raw_chars: 0,
            compressed_chars: 0,
            estimated_tokens_saved: 0,
            categories,
        }
    }

    pub fn savings_percent(&self) -> f64 {
        calc_savings_percent(self.raw_chars, self.compressed_chars)
    }

    fn record(&mut self, family: &str, raw_chars: usize, compressed_chars: usize, tokens_saved: usize) {
        let raw_u64 = raw_chars as u64;
        let comp_u64 = compressed_chars as u64;
        let saved_u64 = tokens_saved as u64;

        self.commands_filtered = self.commands_filtered.saturating_add(1);
        self.raw_chars = self.raw_chars.saturating_add(raw_u64);
        self.compressed_chars = self.compressed_chars.saturating_add(comp_u64);
        self.estimated_tokens_saved = self.estimated_tokens_saved.saturating_add(saved_u64);

        let key = if FAMILIES.contains(&family) {
            family
        } else {
            "other"
        };
        let entry = self.categories.entry(key.to_string()).or_default();
        entry.commands = entry.commands.saturating_add(1);
        entry.raw_chars = entry.raw_chars.saturating_add(raw_u64);
        entry.compressed_chars = entry.compressed_chars.saturating_add(comp_u64);
        entry.estimated_tokens_saved = entry.estimated_tokens_saved.saturating_add(saved_u64);
    }

    fn to_json_value(&self, enabled: bool) -> Value {
        let mut cats = Map::new();
        for family in FAMILIES {
            let cat = self.categories.get(family).cloned().unwrap_or_default();
            cats.insert(
                family.to_string(),
                json!({
                    "commands": cat.commands,
                    "rawChars": cat.raw_chars,
                    "compressedChars": cat.compressed_chars,
                    "estimatedTokensSaved": cat.estimated_tokens_saved,
                    "savingsPercent": round_one_decimal(cat.savings_percent()),
                }),
            );
        }

        json!({
            "enabled": enabled,
            "maxChars": DEFAULT_MAX_CHARS,
            "commandsFiltered": self.commands_filtered,
            "rawChars": self.raw_chars,
            "compressedChars": self.compressed_chars,
            "estimatedTokensSaved": self.estimated_tokens_saved,
            "savingsPercent": round_one_decimal(self.savings_percent()),
            "categories": cats,
        })
    }

    fn from_json_value(val: &Value) -> Option<Self> {
        let obj = val.as_object()?;
        let mut stats = Self::new();
        stats.commands_filtered = obj.get("commandsFiltered").and_then(Value::as_u64).unwrap_or(0);
        stats.raw_chars = obj.get("rawChars").and_then(Value::as_u64).unwrap_or(0);
        stats.compressed_chars = obj.get("compressedChars").and_then(Value::as_u64).unwrap_or(0);
        stats.estimated_tokens_saved = obj
            .get("estimatedTokensSaved")
            .and_then(Value::as_u64)
            .unwrap_or(0);

        if let Some(cats) = obj.get("categories").and_then(Value::as_object) {
            for family in FAMILIES {
                if let Some(c) = cats.get(family).and_then(Value::as_object) {
                    let entry = stats.categories.entry(family.to_string()).or_default();
                    entry.commands = c.get("commands").and_then(Value::as_u64).unwrap_or(0);
                    entry.raw_chars = c.get("rawChars").and_then(Value::as_u64).unwrap_or(0);
                    entry.compressed_chars = c
                        .get("compressedChars")
                        .and_then(Value::as_u64)
                        .unwrap_or(0);
                    entry.estimated_tokens_saved = c
                        .get("estimatedTokensSaved")
                        .and_then(Value::as_u64)
                        .unwrap_or(0);
                }
            }
        }

        Some(stats)
    }
}

struct StatsStore {
    stats: RtkStats,
    stats_path: Option<PathBuf>,
    loaded_path: Option<PathBuf>,
}

impl StatsStore {
    fn new() -> Self {
        Self {
            stats: RtkStats::new(),
            stats_path: None,
            loaded_path: None,
        }
    }

    fn load_if_needed(&mut self, path: &Path) {
        if self.loaded_path.as_deref() == Some(path) {
            return;
        }
        let switching_paths = self.loaded_path.is_some();
        let mut loaded_from_disk = None;
        if let Ok(text) = fs::read_to_string(path) {
            if let Ok(val) = serde_json::from_str::<Value>(&text) {
                loaded_from_disk = RtkStats::from_json_value(&val);
            }
        }
        if let Some(loaded) = loaded_from_disk {
            self.stats = loaded;
        } else if switching_paths {
            self.stats = RtkStats::new();
        }
        self.loaded_path = Some(path.to_path_buf());
    }

    fn save_best_effort(&self, path: &Path) {
        if let Some(parent) = path.parent() {
            if !parent.as_os_str().is_empty() {
                let _ = fs::create_dir_all(parent);
            }
        }
        if let Ok(serialized) = serde_json::to_string_pretty(&self.stats.to_json_value(is_enabled()))
        {
            let _ = fs::write(path, serialized);
        }
    }
}

fn stats_mutex() -> &'static Mutex<StatsStore> {
    RTK_STATS.get_or_init(|| Mutex::new(StatsStore::new()))
}

fn resolve_stats_path(store: &StatsStore, path_override: Option<&str>) -> Option<PathBuf> {
    path_override
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .or_else(|| store.stats_path.clone())
}

fn calc_savings_percent(raw_chars: u64, compressed_chars: u64) -> f64 {
    if raw_chars == 0 {
        return 0.0;
    }
    let saved = raw_chars.saturating_sub(compressed_chars);
    (saved as f64 * 100.0) / (raw_chars as f64)
}

fn round_one_decimal(v: f64) -> f64 {
    (v * 10.0).round() / 10.0
}

pub fn is_enabled() -> bool {
    RTK_ENABLED.load(Ordering::SeqCst)
}

pub fn set_enabled(enabled: bool) {
    RTK_ENABLED.store(enabled, Ordering::SeqCst);
}

pub fn set_stats_path(path: Option<&str>) {
    let mut guard = stats_mutex()
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let next = path
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(PathBuf::from);
    match next {
        Some(p) => {
            guard.stats_path = Some(p.clone());
            guard.load_if_needed(&p);
        }
        None => {
            guard.stats_path = None;
            guard.loaded_path = None;
        }
    }
}

pub fn snapshot_stats(path_override: Option<&str>) -> RtkStats {
    let mut guard = stats_mutex()
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    if let Some(path) = resolve_stats_path(&guard, path_override) {
        if guard.stats.commands_filtered == 0 {
            guard.load_if_needed(&path);
        }
    }
    guard.stats.clone()
}

pub fn reset_stats(path_override: Option<&str>) {
    let mut guard = stats_mutex()
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    guard.stats = RtkStats::new();
    if let Some(path) = resolve_stats_path(&guard, path_override) {
        guard.loaded_path = Some(path.clone());
        guard.save_best_effort(&path);
    }
}

pub fn stats_json_string() -> String {
    let stats = snapshot_stats(None);
    serde_json::to_string(&stats.to_json_value(is_enabled())).unwrap_or_else(|_| "{}".to_string())
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CompressionResult {
    pub output: String,
    pub raw_chars: usize,
    pub compressed_chars: usize,
    pub estimated_tokens_saved: usize,
    pub applied: bool,
    pub rule: String,
    pub family: String,
}

impl CompressionResult {
    pub fn to_json_string(&self) -> String {
        json!({
            "output": self.output,
            "rawChars": self.raw_chars,
            "compressedChars": self.compressed_chars,
            "estimatedTokensSaved": self.estimated_tokens_saved,
            "applied": self.applied,
            "rule": self.rule,
        })
        .to_string()
    }
}

/// Compresses `output` for `command`, respecting global `enabled` / `force_enable`,
/// updating global/persisted stats when active.
pub fn compress_and_record(
    command: &str,
    output: &str,
    max_chars: usize,
    force_enable: bool,
) -> CompressionResult {
    let enabled = force_enable || is_enabled();
    let raw_chars = output.chars().count();

    if !enabled {
        return CompressionResult {
            output: output.to_string(),
            raw_chars,
            compressed_chars: raw_chars,
            estimated_tokens_saved: 0,
            applied: false,
            rule: "disabled".to_string(),
            family: classify_command(command).0.to_string(),
        };
    }

    let result = compress_output(command, output, max_chars);

    let mut guard = stats_mutex()
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let path_opt = guard.stats_path.clone();
    if let Some(ref path) = path_opt {
        if guard.stats.commands_filtered == 0 {
            guard.load_if_needed(path);
        }
    }
    guard.stats.record(
        &result.family,
        result.raw_chars,
        result.compressed_chars,
        result.estimated_tokens_saved,
    );
    if let Some(ref path) = path_opt {
        guard.save_best_effort(path);
    }

    result
}

/// Pure, side-effect-free compression function (does not touch global stats).
pub fn compress_output(command: &str, output: &str, max_chars: usize) -> CompressionResult {
    let raw_chars = output.chars().count();
    let (family, rule) = classify_command(command);

    let stripped = strip_ansi_and_normalize_cr(output);
    let filtered = match rule {
        "git-status" => filter_git_status(&stripped),
        "git-diff" => filter_git_diff(&stripped),
        "git-log" => filter_git_log(&stripped),
        "test" => filter_test_output(&stripped),
        "install" => filter_install_output(&stripped),
        "lint" => filter_lint_output(&stripped),
        "search" => filter_search_output(command, &stripped),
        _ => filter_other_output(&stripped),
    };

    let capped = enforce_max_chars(&filtered, max_chars);
    let compressed_chars = capped.chars().count();
    let estimated_tokens_saved = raw_chars.saturating_sub(compressed_chars) / 4;
    let applied = capped != output;

    CompressionResult {
        output: capped,
        raw_chars,
        compressed_chars,
        estimated_tokens_saved,
        applied,
        rule: rule.to_string(),
        family: family.to_string(),
    }
}

/// Executes the `rtk` shell builtin without mutating compression stats on queries.
pub fn cmd_rtk(args: &[String], stats_path_override: Option<&str>) -> (i32, String, String) {
    let sub = args.first().map(String::as_str).unwrap_or("status");
    match sub {
        "status" => {
            let stats = snapshot_stats(stats_path_override);
            let status_word = if is_enabled() { "enabled" } else { "disabled" };
            let out = format!(
                "RTK: {status_word} (hard cap: {DEFAULT_MAX_CHARS} chars)\n\
                 Commands filtered: {}\n\
                 Raw chars: {}\n\
                 Compressed chars: {}\n\
                 Estimated tokens saved: {}\n\
                 Savings: {:.1}%\n",
                stats.commands_filtered,
                stats.raw_chars,
                stats.compressed_chars,
                stats.estimated_tokens_saved,
                stats.savings_percent()
            );
            (0, out, String::new())
        }
        "gain" => {
            let stats = snapshot_stats(stats_path_override);
            let mut out = String::from(
                "RTK Token Savings Breakdown\n\
                 Family    Commands    Raw Chars   Compressed  Tokens Saved  Savings\n",
            );
            for family in FAMILIES {
                let c = stats.categories.get(family).cloned().unwrap_or_default();
                out.push_str(&format!(
                    "{family:<8}  {:>8}  {:>11}  {:>11}  {:>12}  {:>6.1}%\n",
                    c.commands,
                    c.raw_chars,
                    c.compressed_chars,
                    c.estimated_tokens_saved,
                    c.savings_percent()
                ));
            }
            out.push_str(
                "-------------------------------------------------------------------\n",
            );
            out.push_str(&format!(
                "{:<8}  {:>8}  {:>11}  {:>11}  {:>12}  {:>6.1}%\n",
                "Total",
                stats.commands_filtered,
                stats.raw_chars,
                stats.compressed_chars,
                stats.estimated_tokens_saved,
                stats.savings_percent()
            ));
            (0, out, String::new())
        }
        "on" => {
            set_enabled(true);
            (0, "RTK: enabled\n".to_string(), String::new())
        }
        "off" => {
            set_enabled(false);
            (0, "RTK: disabled\n".to_string(), String::new())
        }
        "reset" => {
            reset_stats(stats_path_override);
            (0, "RTK: stats reset\n".to_string(), String::new())
        }
        "help" | "-h" | "--help" => (0, rtk_usage(), String::new()),
        other => (
            1,
            String::new(),
            format!("rtk: unknown subcommand '{other}'\n{}", rtk_usage()),
        ),
    }
}

fn rtk_usage() -> String {
    "Usage: rtk [status|gain|on|off|reset]\n".to_string()
}

/// Classifies a command line into `(family, rule)`.
pub fn classify_command(command: &str) -> (&'static str, &'static str) {
    let tokens = tokenize_command_head(command);
    if tokens.is_empty() {
        return ("other", "other");
    }

    // Advance past wrappers (`npx`, `bunx`, `pnpx`, `uv run`, `python -m`).
    let mut idx = 0usize;
    while idx < tokens.len() {
        let base = basename(&tokens[idx]);
        if matches!(base, "npx" | "bunx" | "pnpx") {
            idx += 1;
            while idx < tokens.len() && tokens[idx].starts_with('-') {
                idx += 1;
            }
            continue;
        }
        if base == "uv" && tokens.get(idx + 1).map(String::as_str) == Some("run") {
            idx += 2;
            continue;
        }
        if matches!(base, "python" | "python3")
            && tokens.get(idx + 1).map(String::as_str) == Some("-m")
        {
            idx += 2;
            continue;
        }
        break;
    }

    if idx >= tokens.len() {
        return ("other", "other");
    }

    let tool = basename(&tokens[idx]);
    let rest = &tokens[idx + 1..];

    match tool {
        "git" => {
            let sub = first_git_subcommand(rest);
            match sub {
                Some("status") => ("git", "git-status"),
                Some("diff") | Some("show") => ("git", "git-diff"),
                Some("log") => ("git", "git-log"),
                _ => ("git", "git"),
            }
        }
        "vitest" | "jest" | "pytest" => ("test", "test"),
        "cargo" => match rest.first().map(|s| s.as_str()) {
            Some("test") => ("test", "test"),
            Some("clippy") | Some("check") => ("lint", "lint"),
            _ => ("other", "other"),
        },
        "bun" => match rest.first().map(|s| s.as_str()) {
            Some("test") => ("test", "test"),
            Some("install") | Some("i") | Some("add") => ("install", "install"),
            Some("check") => ("lint", "lint"),
            Some("run") => match rest.get(1).map(|s| s.as_str()) {
                Some(s) if s.contains("test") => ("test", "test"),
                Some(s) if s.contains("lint") || s.contains("check") || s.contains("typecheck") => {
                    ("lint", "lint")
                }
                _ => ("other", "other"),
            },
            _ => ("other", "other"),
        },
        "npm" | "pnpm" | "yarn" => match rest.first().map(|s| s.as_str()) {
            Some("test") | Some("t") => ("test", "test"),
            Some("install") | Some("i") | Some("ci") | Some("add") => ("install", "install"),
            Some("run") => match rest.get(1).map(|s| s.as_str()) {
                Some(s) if s.contains("test") => ("test", "test"),
                Some(s) if s.contains("lint") || s.contains("check") || s.contains("typecheck") => {
                    ("lint", "lint")
                }
                _ => ("other", "other"),
            },
            _ => ("other", "other"),
        },
        "tsc" | "eslint" | "biome" => ("lint", "lint"),
        "ls" | "find" | "fd" | "rg" | "grep" => ("search", "search"),
        _ => ("other", "other"),
    }
}

fn tokenize_command_head(command: &str) -> Vec<String> {
    let mut tokens = Vec::new();
    for raw in command.split_whitespace() {
        // Stop at shell control tokens so we classify the primary command cleanly.
        if matches!(raw, "|" | "||" | "&&" | ";") {
            if tokens.is_empty() {
                continue;
            }
            break;
        }
        let cleaned = raw.trim_matches(|c| c == '\'' || c == '"');
        if tokens.is_empty() && is_env_assignment(cleaned) {
            continue;
        }
        if !cleaned.is_empty() {
            tokens.push(cleaned.to_string());
        }
    }
    tokens
}

fn is_env_assignment(token: &str) -> bool {
    let Some((name, _)) = token.split_once('=') else {
        return false;
    };
    !name.is_empty()
        && name
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '_')
        && !name.starts_with(|c: char| c.is_ascii_digit())
}

fn basename(token: &str) -> &str {
    token.rsplit('/').next().unwrap_or(token)
}

fn first_git_subcommand(args: &[String]) -> Option<&str> {
    let mut i = 0usize;
    while i < args.len() {
        let arg = args[i].as_str();
        if matches!(arg, "-C" | "-c" | "--git-dir" | "--work-tree") {
            i += 2;
            continue;
        }
        if arg.starts_with('-') {
            i += 1;
            continue;
        }
        return Some(arg);
    }
    None
}

/// Strips ANSI CSI, OSC, and simple ESC sequences, and collapses `\r` progress overwrites.
pub fn strip_ansi_and_normalize_cr(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut no_ansi = String::with_capacity(input.len());
    let mut i = 0usize;
    let mut chunk_start = 0usize;

    while i < bytes.len() {
        if bytes[i] == 0x1B {
            if chunk_start < i {
                no_ansi.push_str(&input[chunk_start..i]);
            }
            i = skip_escape_sequence(bytes, i);
            chunk_start = i;
        } else {
            i += 1;
        }
    }
    if chunk_start < bytes.len() {
        no_ansi.push_str(&input[chunk_start..]);
    }

    if !no_ansi.contains('\r') {
        return no_ansi;
    }

    // Collapse carriage-return progress overwrites line-by-line while preserving newlines.
    let mut out = String::with_capacity(no_ansi.len());
    for segment in no_ansi.split_inclusive('\n') {
        let has_nl = segment.ends_with('\n');
        let line = if has_nl {
            &segment[..segment.len() - 1]
        } else {
            segment
        };
        let cleaned = line.trim_end_matches('\r');
        if let Some((_, last)) = cleaned.rsplit_once('\r') {
            out.push_str(last);
        } else {
            out.push_str(cleaned);
        }
        if has_nl {
            out.push('\n');
        }
    }
    out
}

fn skip_escape_sequence(bytes: &[u8], esc_idx: usize) -> usize {
    let n = bytes.len();
    if esc_idx + 1 >= n {
        return n;
    }
    match bytes[esc_idx + 1] {
        // CSI: ESC [ ... final byte 0x40..=0x7E
        b'[' => {
            let mut j = esc_idx + 2;
            while j < n {
                if (0x40..=0x7E).contains(&bytes[j]) {
                    return j + 1;
                }
                j += 1;
            }
            n
        }
        // OSC: ESC ] ... BEL (0x07) or ST (ESC \)
        b']' => {
            let mut j = esc_idx + 2;
            while j < n {
                if bytes[j] == 0x07 {
                    return j + 1;
                }
                if bytes[j] == 0x1B && j + 1 < n && bytes[j + 1] == b'\\' {
                    return j + 2;
                }
                j += 1;
            }
            n
        }
        // 3-byte charset / G0-G3 sequences (only consume 3rd byte if ASCII so UTF-8 boundaries hold)
        b'(' | b')' | b'*' | b'+' => {
            if esc_idx + 2 < n && bytes[esc_idx + 2].is_ascii() {
                esc_idx + 3
            } else {
                esc_idx + 1
            }
        }
        // 2-byte ESC sequence (only consume 2nd byte if ASCII so UTF-8 boundaries hold)
        b if b.is_ascii() => esc_idx + 2,
        _ => esc_idx + 1,
    }
}

// ============================================================================
// Tailored Filters
// ============================================================================

fn filter_git_status(input: &str) -> String {
    const MAX_PER_GROUP: usize = 25;

    let mut headers: Vec<String> = Vec::new();
    let mut errors: Vec<String> = Vec::new();
    let mut staged: Vec<String> = Vec::new();
    let mut modified: Vec<String> = Vec::new();
    let mut untracked: Vec<String> = Vec::new();
    let mut conflicts: Vec<String> = Vec::new();

    #[derive(Copy, Clone, PartialEq, Eq)]
    enum Section {
        None,
        Staged,
        Modified,
        Untracked,
        Conflicts,
    }
    let mut section = Section::None;
    let mut clean_hint = false;

    for raw_line in input.lines() {
        let line = raw_line.trim_end();
        let trimmed = line.trim();

        if trimmed.is_empty() {
            continue;
        }
        if is_error_or_warning_line(trimmed) {
            errors.push(trimmed.to_string());
            continue;
        }
        if trimmed.starts_with("On branch ")
            || trimmed.starts_with("HEAD detached")
            || trimmed.starts_with("Your branch ")
            || trimmed.starts_with("## ")
        {
            headers.push(trimmed.to_string());
            continue;
        }
        if trimmed.contains("nothing to commit") {
            clean_hint = true;
            continue;
        }
        if trimmed.starts_with("Changes to be committed:") {
            section = Section::Staged;
            continue;
        }
        if trimmed.starts_with("Changes not staged for commit:") {
            section = Section::Modified;
            continue;
        }
        if trimmed.starts_with("Untracked files:") {
            section = Section::Untracked;
            continue;
        }
        if trimmed.starts_with("Unmerged paths:") {
            section = Section::Conflicts;
            continue;
        }
        if trimmed.starts_with("(use \"git ") || trimmed.starts_with("(fix conflicts") {
            continue;
        }

        // Short / porcelain format: `XY path`
        if section == Section::None && is_git_short_status_line(line) {
            let bytes = line.as_bytes();
            let x = bytes[0] as char;
            let y = bytes[1] as char;
            let path = line[3..].trim().to_string();
            if x == '?' && y == '?' {
                untracked.push(path);
            } else if matches!(
                (x, y),
                ('U', _) | (_, 'U') | ('A', 'A') | ('D', 'D')
            ) {
                conflicts.push(format!("{x}{y} {path}"));
            } else {
                if x != ' ' && x != '?' && x != '!' {
                    staged.push(format!("{x} {path}"));
                }
                if y != ' ' && y != '?' && y != '!' {
                    modified.push(format!("{y} {path}"));
                }
            }
            continue;
        }

        match section {
            Section::Staged => staged.push(trimmed.to_string()),
            Section::Modified => modified.push(trimmed.to_string()),
            Section::Untracked => untracked.push(trimmed.to_string()),
            Section::Conflicts => conflicts.push(trimmed.to_string()),
            Section::None => {
                headers.push(trimmed.to_string());
            }
        }
    }

    if staged.is_empty()
        && modified.is_empty()
        && untracked.is_empty()
        && conflicts.is_empty()
        && !clean_hint
    {
        return filter_other_output(input);
    }

    let mut out = String::new();
    for e in &errors {
        out.push_str(e);
        out.push('\n');
    }
    for h in &headers {
        out.push_str(h);
        out.push('\n');
    }

    if clean_hint
        && staged.is_empty()
        && modified.is_empty()
        && untracked.is_empty()
        && conflicts.is_empty()
    {
        out.push_str("clean working tree\n");
        return out;
    }

    append_capped_group(&mut out, "conflicts", &conflicts, MAX_PER_GROUP);
    append_capped_group(&mut out, "staged", &staged, MAX_PER_GROUP);
    append_capped_group(&mut out, "modified", &modified, MAX_PER_GROUP);
    append_capped_group(&mut out, "untracked", &untracked, MAX_PER_GROUP);
    out
}

fn is_git_short_status_line(line: &str) -> bool {
    let b = line.as_bytes();
    if b.len() < 4 || b[2] != b' ' {
        return false;
    }
    let valid = |c: u8| matches!(c, b' ' | b'M' | b'A' | b'D' | b'R' | b'C' | b'U' | b'T' | b'?' | b'!');
    valid(b[0]) && valid(b[1]) && (b[0] != b' ' || b[1] != b' ')
}

fn append_capped_group(out: &mut String, label: &str, items: &[String], cap: usize) {
    if items.is_empty() {
        return;
    }
    out.push_str(&format!("{label} ({}):\n", items.len()));
    for item in items.iter().take(cap) {
        out.push_str("  ");
        out.push_str(item);
        out.push('\n');
    }
    if items.len() > cap {
        out.push_str(&format!("  ... (+{} more)\n", items.len() - cap));
    }
}

fn filter_git_diff(input: &str) -> String {
    const MAX_LINES_PER_FILE: usize = 120;
    const MAX_TOTAL_LINES: usize = 600;

    let lines: Vec<&str> = input.lines().collect();
    if lines.is_empty() {
        return String::new();
    }

    let mut out_lines: Vec<String> = Vec::new();
    let mut current_file = String::from("diff");
    let mut file_lines: Vec<String> = Vec::new();
    let mut ctx_buffer: Vec<String> = Vec::new();
    let mut in_hunk = false;
    let mut seen_change_in_hunk = false;
    let mut saw_diff_structure = false;

    let flush_ctx = |ctx: &mut Vec<String>, dest: &mut Vec<String>, seen_change: bool| {
        if ctx.is_empty() {
            return;
        }
        if !seen_change {
            // Leading context before first change in hunk: keep at most 1 trailing line.
            if ctx.len() > 1 {
                dest.push(format!(" ... ({} unchanged lines)", ctx.len() - 1));
            }
            if let Some(last) = ctx.last() {
                dest.push(last.clone());
            }
        } else if ctx.len() <= 2 {
            dest.extend(ctx.iter().cloned());
        } else {
            dest.push(ctx[0].clone());
            dest.push(format!(" ... ({} unchanged lines)", ctx.len() - 2));
            dest.push(ctx[ctx.len() - 1].clone());
        }
        ctx.clear();
    };

    let flush_file = |file_buf: &mut Vec<String>, out: &mut Vec<String>, file_name: &str| {
        if file_buf.is_empty() {
            return;
        }
        if file_buf.len() > MAX_LINES_PER_FILE {
            let omitted = file_buf.len() - MAX_LINES_PER_FILE;
            out.extend(file_buf.drain(..MAX_LINES_PER_FILE));
            out.push(format!("... [truncated {omitted} diff lines in {file_name}]"));
            file_buf.clear();
        } else {
            out.append(file_buf);
        }
    };

    for raw in lines {
        let line = raw.trim_end();
        if line.starts_with("diff --git ") {
            saw_diff_structure = true;
            flush_ctx(&mut ctx_buffer, &mut file_lines, seen_change_in_hunk);
            flush_file(&mut file_lines, &mut out_lines, &current_file);
            current_file = line
                .split_whitespace()
                .last()
                .unwrap_or("diff")
                .trim_start_matches("b/")
                .to_string();
            in_hunk = false;
            seen_change_in_hunk = false;
            file_lines.push(line.to_string());
            continue;
        }

        if line.starts_with("index ") && !in_hunk {
            saw_diff_structure = true;
            continue;
        }

        if line.starts_with("--- ")
            || line.starts_with("+++ ")
            || line.starts_with("new file ")
            || line.starts_with("deleted file ")
            || line.starts_with("rename ")
            || line.starts_with("Binary files ")
        {
            saw_diff_structure = true;
            flush_ctx(&mut ctx_buffer, &mut file_lines, seen_change_in_hunk);
            in_hunk = false;
            seen_change_in_hunk = false;
            file_lines.push(line.to_string());
            continue;
        }

        if line.starts_with("@@ ") {
            saw_diff_structure = true;
            flush_ctx(&mut ctx_buffer, &mut file_lines, seen_change_in_hunk);
            in_hunk = true;
            seen_change_in_hunk = false;
            file_lines.push(line.to_string());
            continue;
        }

        if in_hunk {
            if line.starts_with('+') || line.starts_with('-') || line.starts_with('\\') {
                flush_ctx(&mut ctx_buffer, &mut file_lines, seen_change_in_hunk);
                seen_change_in_hunk = true;
                file_lines.push(line.to_string());
            } else {
                ctx_buffer.push(line.to_string());
            }
        } else {
            file_lines.push(line.to_string());
        }
    }

    flush_ctx(&mut ctx_buffer, &mut file_lines, seen_change_in_hunk);
    flush_file(&mut file_lines, &mut out_lines, &current_file);

    if !saw_diff_structure {
        return filter_other_output(input);
    }

    if out_lines.len() > MAX_TOTAL_LINES {
        let omitted = out_lines.len() - MAX_TOTAL_LINES;
        out_lines.truncate(MAX_TOTAL_LINES);
        out_lines.push(format!("... [truncated {omitted} diff lines]"));
    }

    let mut result = out_lines.join("\n");
    if input.ends_with('\n') && !result.is_empty() {
        result.push('\n');
    }
    result
}

fn filter_git_log(input: &str) -> String {
    const MAX_COMMITS: usize = 50;

    let mut commits: Vec<String> = Vec::new();
    let mut errors: Vec<String> = Vec::new();
    let mut current_hash: Option<String> = None;
    let mut current_refs: Option<String> = None;
    let mut current_subject: Option<String> = None;
    let mut saw_commit_blocks = false;

    let flush_commit = |hash: &mut Option<String>,
                        refs: &mut Option<String>,
                        subj: &mut Option<String>,
                        out: &mut Vec<String>| {
        if let Some(h) = hash.take() {
            let r = refs.take();
            let s = subj.take().unwrap_or_else(|| "(no message)".to_string());
            match r {
                Some(ref_part) => out.push(format!("{h} {ref_part} {s}")),
                None => out.push(format!("{h} {s}")),
            }
        }
    };

    for raw in input.lines() {
        let line = raw.trim_end();
        let trimmed = line.trim();

        if is_error_or_warning_line(trimmed) && current_hash.is_none() {
            errors.push(trimmed.to_string());
            continue;
        }

        if let Some(rest) = line.strip_prefix("commit ") {
            let mut parts = rest.splitn(2, ' ');
            let hash_token = parts.next().unwrap_or("").trim();
            if hash_token.len() >= 7 && hash_token.chars().all(|c| c.is_ascii_hexdigit()) {
                saw_commit_blocks = true;
                flush_commit(
                    &mut current_hash,
                    &mut current_refs,
                    &mut current_subject,
                    &mut commits,
                );
                let short_hash = &hash_token[..hash_token.len().min(8)];
                current_hash = Some(short_hash.to_string());
                current_refs = parts
                    .next()
                    .map(str::trim)
                    .filter(|s| s.starts_with('(') && s.ends_with(')'))
                    .map(ToString::to_string);
                continue;
            }
        }

        if current_hash.is_some() {
            if trimmed.is_empty()
                || line.starts_with("Author:")
                || line.starts_with("Date:")
                || line.starts_with("Merge:")
                || line.starts_with("AuthorDate:")
                || line.starts_with("Commit:")
                || line.starts_with("CommitDate:")
            {
                continue;
            }
            if current_subject.is_none() {
                current_subject = Some(trimmed.to_string());
            }
            continue;
        }

        // Check `--oneline` format: `<hex>=7..40 <subject>`
        if let Some((first, rest)) = trimmed.split_once(' ') {
            if first.len() >= 7 && first.chars().all(|c| c.is_ascii_hexdigit()) {
                let short = &first[..first.len().min(8)];
                commits.push(format!("{short} {}", rest.trim()));
                continue;
            }
        }
    }

    flush_commit(
        &mut current_hash,
        &mut current_refs,
        &mut current_subject,
        &mut commits,
    );

    if !saw_commit_blocks && commits.is_empty() {
        return filter_other_output(input);
    }

    let mut out = String::new();
    for e in errors {
        out.push_str(&e);
        out.push('\n');
    }
    let total = commits.len();
    for c in commits.into_iter().take(MAX_COMMITS) {
        out.push_str(&c);
        out.push('\n');
    }
    if total > MAX_COMMITS {
        out.push_str(&format!("... (+{} more commits)\n", total - MAX_COMMITS));
    }
    out
}

fn filter_test_output(input: &str) -> String {
    let mut kept: Vec<String> = Vec::new();
    let mut collapsed_passes = 0usize;
    let mut in_failure_block = false;
    let mut in_cargo_stdout = false;
    let mut saw_runner_summary = false;

    for raw in input.lines() {
        let line = raw.trim_end();
        let trimmed = line.trim();
        let is_indented = line.starts_with(' ') || line.starts_with('\t');

        if in_cargo_stdout {
            if trimmed == "failures:" {
                in_cargo_stdout = false;
                kept.push(line.to_string());
                continue;
            }
            if trimmed.starts_with("test result:") {
                in_cargo_stdout = false;
                in_failure_block = false;
                saw_runner_summary = true;
                kept.push(line.to_string());
                continue;
            }
            kept.push(line.to_string());
            continue;
        }

        if is_test_summary_line(trimmed) && !(in_failure_block && is_indented) {
            in_failure_block = false;
            saw_runner_summary = true;
            kept.push(line.to_string());
            continue;
        }

        if is_test_failure_start(trimmed) {
            in_failure_block = true;
            if trimmed.starts_with("---- ") && trimmed.ends_with(" ----") {
                in_cargo_stdout = true;
            }
            kept.push(line.to_string());
            continue;
        }

        if is_test_passing_line(trimmed) && !(in_failure_block && is_indented) {
            in_failure_block = false;
            collapsed_passes += 1;
            continue;
        }

        if in_failure_block {
            kept.push(line.to_string());
            continue;
        }

        if is_test_noise_line(trimmed) {
            continue;
        }

        if is_error_or_warning_line(trimmed) || !trimmed.is_empty() {
            kept.push(line.to_string());
        }
    }

    if collapsed_passes == 0 && kept.is_empty() {
        return filter_other_output(input);
    }

    let mut out = String::new();
    if collapsed_passes > 0 {
        out.push_str(&format!(
            "[RTK test: {collapsed_passes} passing lines collapsed]\n"
        ));
    } else if !saw_runner_summary && kept.is_empty() {
        return filter_other_output(input);
    }

    for line in kept {
        out.push_str(&line);
        out.push('\n');
    }
    out
}

fn is_test_passing_line(trimmed: &str) -> bool {
    if trimmed.is_empty() {
        return false;
    }
    // cargo test: `test foo::bar ... ok`
    if trimmed.starts_with("test ") && trimmed.ends_with("... ok") {
        return true;
    }
    // bun test: `(pass) ...`
    if trimmed.starts_with("(pass) ") || trimmed.starts_with("(skip) ") {
        return true;
    }
    // vitest / jest: `✓ ...` or `✔ ...` or `PASS ...` or `○ skipped`
    if trimmed.starts_with("✓ ")
        || trimmed.starts_with("✔ ")
        || trimmed.starts_with("PASS ")
        || trimmed.starts_with("○ ")
        || trimmed.starts_with("↓ ")
    {
        return true;
    }
    // pytest: `path::test_name PASSED` / `SKIPPED`
    if (trimmed.ends_with(" PASSED") || trimmed.ends_with(" SKIPPED"))
        && !trimmed.contains("FAILED")
    {
        return true;
    }
    false
}

fn is_test_failure_start(trimmed: &str) -> bool {
    if trimmed.is_empty() {
        return false;
    }
    (trimmed.starts_with("test ") && trimmed.ends_with("... FAILED"))
        || trimmed == "failures:"
        || (trimmed.starts_with("---- ") && trimmed.ends_with(" ----"))
        || trimmed.starts_with("(fail) ")
        || trimmed.starts_with("FAIL ")
        || trimmed.starts_with("✗ ")
        || trimmed.starts_with("✕ ")
        || trimmed.starts_with("× ")
        || trimmed.starts_with("● ")
        || trimmed.starts_with("FAILED ")
        || trimmed.starts_with("ERROR ")
        || trimmed.contains("=== FAILURES ===")
        || trimmed.contains("=== ERRORS ===")
        || (trimmed.starts_with("___") && trimmed.ends_with("___"))
        || trimmed.starts_with("thread '") && trimmed.contains("panicked at")
        || trimmed.starts_with("error:")
        || trimmed.starts_with("error[")
        || trimmed.starts_with("AssertionError")
}

fn is_test_summary_line(trimmed: &str) -> bool {
    trimmed.starts_with("test result:")
        || trimmed.starts_with("Ran ")
        || trimmed.starts_with("Test Files")
        || trimmed.starts_with("Tests ")
        || trimmed.starts_with("Test Suites:")
        || trimmed.starts_with("Snapshots:")
        || trimmed.starts_with("Time:")
        || trimmed.contains("=== short test summary info ===")
        || (trimmed.starts_with("===") && (trimmed.contains(" passed") || trimmed.contains(" failed")))
        || (trimmed.ends_with(" pass") && trimmed.split_whitespace().next().is_some_and(|w| w.chars().all(|c| c.is_ascii_digit())))
        || (trimmed.ends_with(" fail") && trimmed.split_whitespace().next().is_some_and(|w| w.chars().all(|c| c.is_ascii_digit())))
        || (trimmed.ends_with(" error") && trimmed.split_whitespace().next().is_some_and(|w| w.chars().all(|c| c.is_ascii_digit())))
}

fn is_test_noise_line(trimmed: &str) -> bool {
    if trimmed.is_empty() {
        return true;
    }
    trimmed.starts_with("running ") && trimmed.ends_with(" tests")
        || trimmed == "running 0 tests"
        || trimmed == "running 1 test"
        || trimmed.starts_with("bun test v")
        || trimmed.starts_with("platform ")
        || trimmed.starts_with("cachedir:")
        || trimmed.starts_with("rootdir:")
        || trimmed.starts_with("collecting ...")
        || (trimmed.starts_with("collected ") && trimmed.ends_with(" items"))
        || trimmed.chars().all(|c| c == '.')
}

fn filter_install_output(input: &str) -> String {
    let mut kept: Vec<String> = Vec::new();
    let mut collapsed = 0usize;

    for raw in input.lines() {
        let line = raw.trim_end();
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        if is_error_or_warning_line(trimmed) || is_install_summary_line(trimmed) {
            kept.push(line.to_string());
        } else if is_install_noise_line(trimmed) {
            collapsed += 1;
        } else {
            kept.push(line.to_string());
        }
    }

    let mut out = String::new();
    if collapsed > 0 {
        out.push_str(&format!(
            "[RTK install: collapsed {collapsed} resolution/download lines]\n"
        ));
    }
    for line in kept {
        out.push_str(&line);
        out.push('\n');
    }
    out
}

fn is_install_summary_line(trimmed: &str) -> bool {
    let lower = trimmed.to_ascii_lowercase();
    lower.contains("packages installed")
        || lower.contains("package installed")
        || lower.starts_with("added ")
        || lower.starts_with("removed ")
        || lower.starts_with("changed ")
        || lower.starts_with("up to date")
        || lower.starts_with("already up to date")
        || lower.starts_with("done in ")
        || lower.starts_with("+ ")
        || lower.starts_with("- ")
        || lower.contains("vulnerabilities")
        || lower.starts_with("checked ")
}

fn is_install_noise_line(trimmed: &str) -> bool {
    let lower = trimmed.to_ascii_lowercase();
    lower.starts_with("resolving")
        || lower.starts_with("resolved")
        || lower.starts_with("downloading")
        || lower.starts_with("fetching")
        || lower.starts_with("extracting")
        || lower.starts_with("linking")
        || lower.starts_with("saved lockfile")
        || lower.starts_with("progress:")
        || lower.starts_with("npm http ")
        || lower.starts_with("npm sill ")
        || lower.starts_with("reify:")
        || lower.starts_with("idealtree")
        || lower.starts_with("packages:")
        || matches!(trimmed, "|" | "/" | "-" | "\\")
}

fn filter_lint_output(input: &str) -> String {
    let mut file_order: Vec<String> = Vec::new();
    let mut by_file: HashMap<String, Vec<(String, usize)>> = HashMap::new();
    let mut other_lines: Vec<String> = Vec::new();
    let mut current_eslint_file: Option<String> = None;

    for raw in input.lines() {
        let line = raw.trim_end();
        let trimmed = line.trim();
        if trimmed.is_empty() {
            current_eslint_file = None;
            continue;
        }

        if let Some((file, loc, rest)) = parse_file_diagnostic(trimmed) {
            current_eslint_file = None;
            record_lint_diag(&mut file_order, &mut by_file, &file, &format!("{loc}: {rest}"));
            continue;
        }

        // ESLint stylish format: file header followed by indented `line:col  severity  msg  rule`.
        if !line.starts_with(' ') && !line.starts_with('\t') && looks_like_file_path(trimmed) {
            current_eslint_file = Some(trimmed.to_string());
            continue;
        }
        if let Some(ref file) = current_eslint_file {
            if line.starts_with(' ') || line.starts_with('\t') {
                record_lint_diag(&mut file_order, &mut by_file, file, trimmed);
                continue;
            }
            current_eslint_file = None;
        }

        other_lines.push(trimmed.to_string());
    }

    if file_order.is_empty() {
        return filter_other_output(input);
    }

    let mut out = String::new();
    for file in file_order {
        if let Some(entries) = by_file.get(&file) {
            out.push_str(&format!("{file} ({} diagnostic(s)):\n", entries.iter().map(|(_, c)| *c).sum::<usize>()));
            for (msg, count) in entries {
                if *count > 1 {
                    out.push_str(&format!("  {msg} (x{count})\n"));
                } else {
                    out.push_str(&format!("  {msg}\n"));
                }
            }
        }
    }
    for line in other_lines {
        out.push_str(&line);
        out.push('\n');
    }
    out
}

fn record_lint_diag(
    file_order: &mut Vec<String>,
    by_file: &mut HashMap<String, Vec<(String, usize)>>,
    file: &str,
    msg: &str,
) {
    if !by_file.contains_key(file) {
        file_order.push(file.to_string());
    }
    let list = by_file.entry(file.to_string()).or_default();
    let normalized_new = normalize_lint_message(msg);
    if let Some((_, count)) = list
        .iter_mut()
        .find(|(existing, _)| normalize_lint_message(existing) == normalized_new)
    {
        *count += 1;
    } else {
        list.push((msg.to_string(), 1));
    }
}

fn normalize_lint_message(msg: &str) -> &str {
    // Strip leading `line:col:` or `line:col  ` so identical diagnostics at different lines dedup cleanly.
    let bytes = msg.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() && bytes[i].is_ascii_digit() {
        i += 1;
    }
    if i > 0 && i < bytes.len() && bytes[i] == b':' {
        let mut j = i + 1;
        while j < bytes.len() && bytes[j].is_ascii_digit() {
            j += 1;
        }
        if j > i + 1 && j < bytes.len() && (bytes[j] == b':' || bytes[j] == b' ') {
            return msg[j + 1..].trim_start_matches([' ', '-']).trim();
        }
    }
    msg.trim()
}

fn parse_file_diagnostic(trimmed: &str) -> Option<(String, String, String)> {
    // Format 1: `path/file.ts(12,5): error TS2322: ...`
    if let Some(open_paren) = trimmed.find('(') {
        if let Some(rel_close) = trimmed[open_paren..].find("):") {
            let close_paren = open_paren + rel_close;
            let coords = &trimmed[open_paren + 1..close_paren];
            if let Some((line_s, col_s)) = coords.split_once(',') {
                if !line_s.is_empty()
                    && line_s.chars().all(|c| c.is_ascii_digit())
                    && !col_s.is_empty()
                    && col_s.chars().all(|c| c.is_ascii_digit())
                {
                    let file = trimmed[..open_paren].trim();
                    let rest = trimmed[close_paren + 2..].trim();
                    if looks_like_file_path(file) && !rest.is_empty() {
                        return Some((
                            file.to_string(),
                            format!("{line_s}:{col_s}"),
                            rest.to_string(),
                        ));
                    }
                }
            }
        }
    }

    // Format 2: `path/file.ts:12:5: error ...` or `path/file.ts:12:5 - error ...`
    let mut parts = trimmed.splitn(4, ':');
    let file = parts.next()?;
    let line_s = parts.next()?;
    let col_s_raw = parts.next()?;
    if looks_like_file_path(file)
        && !line_s.is_empty()
        && line_s.chars().all(|c| c.is_ascii_digit())
    {
        if let Some((col_s, trailing)) = col_s_raw.split_once(' ') {
            if !col_s.is_empty() && col_s.chars().all(|c| c.is_ascii_digit()) {
                let tail = match parts.next() {
                    Some(p) => format!("{trailing}:{p}"),
                    None => trailing.to_string(),
                };
                return Some((
                    file.to_string(),
                    format!("{line_s}:{col_s}"),
                    tail.trim_start_matches(['-', ' ']).to_string(),
                ));
            }
        } else if !col_s_raw.is_empty() && col_s_raw.chars().all(|c| c.is_ascii_digit()) {
            if let Some(rest) = parts.next() {
                return Some((
                    file.to_string(),
                    format!("{line_s}:{col_s_raw}"),
                    rest.trim().to_string(),
                ));
            }
        }
    }

    None
}

fn looks_like_file_path(s: &str) -> bool {
    !s.is_empty()
        && !s.contains(' ')
        && (s.contains('/') || s.contains('\\') || s.contains('.'))
        && !s.starts_with("http://")
        && !s.starts_with("https://")
}

fn filter_search_output(command: &str, input: &str) -> String {
    const MAX_MATCHES_PER_FILE: usize = 15;
    const MAX_FILES: usize = 60;
    const MAX_LIST_ITEMS: usize = 100;

    let mut file_order: Vec<String> = Vec::new();
    let mut matches_by_file: HashMap<String, Vec<String>> = HashMap::new();
    let mut plain_lines: Vec<String> = Vec::new();
    let mut errors: Vec<String> = Vec::new();

    let head_tokens = tokenize_command_head(command);
    let tool = head_tokens.first().map(|s| basename(s)).unwrap_or("");
    let is_match_tool = matches!(tool, "rg" | "grep");

    for raw in input.lines() {
        let line = raw.trim_end();
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        if is_error_or_warning_line(trimmed) {
            errors.push(trimmed.to_string());
            continue;
        }
        if is_match_tool {
            if let Some((file, rest)) = split_search_match_line(line) {
                if !matches_by_file.contains_key(file) {
                    file_order.push(file.to_string());
                }
                matches_by_file
                    .entry(file.to_string())
                    .or_default()
                    .push(rest.to_string());
                continue;
            }
        }
        plain_lines.push(line.to_string());
    }

    if !file_order.is_empty() {
        let mut out = String::new();
        for e in errors {
            out.push_str(&e);
            out.push('\n');
        }
        let total_files = file_order.len();
        for file in file_order.into_iter().take(MAX_FILES) {
            if let Some(hits) = matches_by_file.get(&file) {
                if hits.len() == 1 {
                    out.push_str(&format!("{file}:{}\n", hits[0]));
                } else {
                    out.push_str(&format!("{file} ({} matches):\n", hits.len()));
                    for hit in hits.iter().take(MAX_MATCHES_PER_FILE) {
                        out.push_str("  ");
                        out.push_str(hit);
                        out.push('\n');
                    }
                    if hits.len() > MAX_MATCHES_PER_FILE {
                        out.push_str(&format!(
                            "  ... (+{} more)\n",
                            hits.len() - MAX_MATCHES_PER_FILE
                        ));
                    }
                }
            }
        }
        if total_files > MAX_FILES {
            out.push_str(&format!("... (+{} more files)\n", total_files - MAX_FILES));
        }
        for p in plain_lines.into_iter().take(20) {
            out.push_str(&p);
            out.push('\n');
        }
        return out;
    }

    // Directory/file listing (`ls`, `find`, `fd`, `rg --files`): dedup consecutive + cap.
    let mut deduped: Vec<String> = Vec::new();
    for line in plain_lines {
        if deduped.last().map(String::as_str) != Some(line.as_str()) {
            deduped.push(line);
        }
    }

    let mut out = String::new();
    for e in errors {
        out.push_str(&e);
        out.push('\n');
    }
    let total = deduped.len();
    for item in deduped.into_iter().take(MAX_LIST_ITEMS) {
        out.push_str(&item);
        out.push('\n');
    }
    if total > MAX_LIST_ITEMS {
        out.push_str(&format!("... (+{} more)\n", total - MAX_LIST_ITEMS));
    }
    out
}

fn split_search_match_line(line: &str) -> Option<(&str, &str)> {
    let colon1 = line.find(':')?;
    let file = &line[..colon1];
    if !looks_like_file_path(file) {
        return None;
    }
    let rest = &line[colon1 + 1..];
    if rest.is_empty() {
        return None;
    }
    Some((file, rest))
}

fn filter_other_output(input: &str) -> String {
    let trimmed = input.trim();
    if ((trimmed.starts_with('{') && trimmed.ends_with('}'))
        || (trimmed.starts_with('[') && trimmed.ends_with(']')))
        && trimmed.contains('\n')
    {
        if let Ok(val) = serde_json::from_str::<Value>(trimmed) {
            if let Ok(compact) = serde_json::to_string(&val) {
                if compact.len() < trimmed.len() {
                    return if input.ends_with('\n') {
                        format!("{compact}\n")
                    } else {
                        compact
                    };
                }
            }
        }
    }

    // Collapse consecutive duplicate lines and oversized blank line runs.
    let mut out_lines: Vec<String> = Vec::new();
    let mut prev_line: Option<String> = None;
    let mut repeat_count: usize = 0;
    let mut blank_run: usize = 0;

    let flush_repeats = |prev: &mut Option<String>, count: &mut usize, dest: &mut Vec<String>| {
        if let Some(line) = prev.take() {
            if *count >= 2 && (line.len() * *count > line.len() + 18 || *count >= 3) {
                dest.push(format!("{line} (repeated {}x)", *count));
            } else {
                for _ in 0..*count {
                    dest.push(line.clone());
                }
            }
            *count = 0;
        }
    };

    for raw in input.lines() {
        let line = raw.trim_end();
        if line.is_empty() {
            flush_repeats(&mut prev_line, &mut repeat_count, &mut out_lines);
            blank_run += 1;
            if blank_run == 1 {
                out_lines.push(String::new());
            }
            continue;
        }
        blank_run = 0;

        if prev_line.as_deref() == Some(line) {
            repeat_count += 1;
        } else {
            flush_repeats(&mut prev_line, &mut repeat_count, &mut out_lines);
            prev_line = Some(line.to_string());
            repeat_count = 1;
        }
    }
    flush_repeats(&mut prev_line, &mut repeat_count, &mut out_lines);

    let mut result = out_lines.join("\n");
    if input.ends_with('\n') && !result.is_empty() {
        result.push('\n');
    }
    result
}

fn is_error_or_warning_line(trimmed: &str) -> bool {
    let lower = trimmed.to_ascii_lowercase();
    lower.starts_with("error:")
        || lower.starts_with("error[")
        || lower.starts_with("fatal:")
        || lower.starts_with("warning:")
        || lower.starts_with("warn:")
        || lower.starts_with("npm err!")
        || lower.starts_with("npm warn")
        || lower.contains("permission denied")
        || lower.contains("no such file or directory")
}

// ============================================================================
// UTF-8-Safe Hard Max Character Cap
// ============================================================================

/// Enforces `max_chars` (`0` means `DEFAULT_MAX_CHARS`) with head+tail preservation,
/// strictly respecting UTF-8 character boundaries.
pub fn enforce_max_chars(input: &str, max_chars: usize) -> String {
    let limit = if max_chars == 0 {
        DEFAULT_MAX_CHARS
    } else {
        max_chars
    };

    let total_chars = input.chars().count();
    if total_chars <= limit {
        return input.to_string();
    }

    // Reserve space for the truncation notice; iterate to handle digit-width changes.
    let mut budget = limit.saturating_sub(56);
    for _ in 0..4 {
        let omitted = total_chars.saturating_sub(budget);
        let marker = format!(
            "\n...[RTK truncated {omitted} chars / ~{} tokens]...\n",
            omitted / 4
        );
        let marker_chars = marker.chars().count();
        if marker_chars >= limit {
            return take_first_chars(input, limit).to_string();
        }
        let exact_budget = limit - marker_chars;
        if exact_budget == budget {
            let head_chars = (exact_budget * 65) / 100;
            let tail_chars = exact_budget - head_chars;
            let head = take_first_chars(input, head_chars);
            let tail = take_last_chars(input, tail_chars);
            return format!("{head}{marker}{tail}");
        }
        budget = exact_budget;
    }

    // Fallback if digit width oscillated on the boundary: clamp tail to fit `limit`.
    let omitted = total_chars.saturating_sub(budget);
    let marker = format!(
        "\n...[RTK truncated {omitted} chars / ~{} tokens]...\n",
        omitted / 4
    );
    let marker_chars = marker.chars().count();
    if marker_chars >= limit {
        return take_first_chars(input, limit).to_string();
    }
    let remaining = limit - marker_chars;
    let head_chars = (remaining * 65) / 100;
    let tail_chars = remaining - head_chars;
    let head = take_first_chars(input, head_chars);
    let tail = take_last_chars(input, tail_chars);
    format!("{head}{marker}{tail}")
}

fn take_first_chars(s: &str, count: usize) -> &str {
    if count == 0 {
        return "";
    }
    match s.char_indices().nth(count) {
        Some((idx, _)) => &s[..idx],
        None => s,
    }
}

fn take_last_chars(s: &str, count: usize) -> &str {
    if count == 0 {
        return "";
    }
    match s.char_indices().rev().nth(count - 1) {
        Some((idx, _)) => &s[idx..],
        None => s,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ansi_csi_osc_and_cr_stripping() {
        let raw = "\x1b[31merror\x1b[0m: \x1b]8;;https://v.dev\x07link\x1b]8;;\x07\n\
                   Downloading 10%\rDownloading 100%\rDone!\n";
        let cleaned = strip_ansi_and_normalize_cr(raw);
        assert_eq!(cleaned, "error: link\nDone!\n");
    }

    #[test]
    fn ansi_escape_sequences_before_multibyte_utf8_do_not_panic() {
        assert_eq!(strip_ansi_and_normalize_cr("\x1Bé"), "é");
        assert_eq!(strip_ansi_and_normalize_cr("\x1B(é"), "(é");
        assert_eq!(strip_ansi_and_normalize_cr("\x1B)🚀"), ")🚀");
        assert_eq!(strip_ansi_and_normalize_cr("\x1B[31mé"), "é");
        // Valid 3-byte charset sequence followed by multibyte UTF-8 still strips cleanly.
        assert_eq!(strip_ansi_and_normalize_cr("\x1B(Bé"), "é");
        // Truncated escape sequence at end of string is safe.
        assert_eq!(strip_ansi_and_normalize_cr("\x1B("), "(");
        assert_eq!(strip_ansi_and_normalize_cr("\x1B"), "");
    }

    #[test]
    fn filter_git_status_groups_and_caps() {
        let mut raw = String::from("On branch main\nChanges to be committed:\n  modified: a.rs\n");
        raw.push_str("Changes not staged for commit:\n  modified: b.rs\n");
        raw.push_str("Untracked files:\n");
        for i in 0..40 {
            raw.push_str(&format!("  untracked_{i}.txt\n"));
        }
        let res = compress_output("git status", &raw, 0);
        assert_eq!(res.family, "git");
        assert_eq!(res.rule, "git-status");
        assert!(res.applied);
        assert!(res.output.contains("On branch main"));
        assert!(res.output.contains("staged (1):"));
        assert!(res.output.contains("modified (1):"));
        assert!(res.output.contains("untracked (40):"));
        assert!(res.output.contains("... (+15 more)"));
    }

    #[test]
    fn filter_git_diff_trims_context_and_preserves_changes() {
        let mut raw = String::from(
            "diff --git a/src/main.rs b/src/main.rs\n\
             index 1234567..89abcde 100644\n\
             --- a/src/main.rs\n\
             +++ b/src/main.rs\n\
             @@ -1,20 +1,20 @@\n",
        );
        for i in 1..=8 {
            raw.push_str(&format!(" context line {i}\n"));
        }
        raw.push_str("-old_value();\n+new_value();\n");
        for i in 9..=16 {
            raw.push_str(&format!(" trailing line {i}\n"));
        }

        let res = compress_output("git diff", &raw, 0);
        assert_eq!(res.rule, "git-diff");
        assert!(res.output.contains("diff --git a/src/main.rs b/src/main.rs"));
        assert!(res.output.contains("--- a/src/main.rs"));
        assert!(res.output.contains("+++ b/src/main.rs"));
        assert!(res.output.contains("@@ -1,20 +1,20 @@"));
        assert!(res.output.contains("-old_value();"));
        assert!(res.output.contains("+new_value();"));
        assert!(res.output.contains("unchanged lines"));
        assert!(!res.output.contains("index 1234567"));
    }

    #[test]
    fn filter_git_log_collapses_bodies_and_trailers() {
        let raw = "\
commit 0123456789abcdef0123456789abcdef01234567 (HEAD -> main)
Author: Alice <alice@example.com>
Date:   Mon Dec 29 09:00:00 2026 +0000

    feat: add rtk compressor

    Detailed body paragraph that should be collapsed.
    Signed-off-by: Alice <alice@example.com>

commit fedcba9876543210fedcba9876543210fedcba98
Author: Bob <bob@example.com>
Date:   Sun Dec 28 12:00:00 2026 +0000

    fix: edge case
";
        let res = compress_output("git log", raw, 0);
        assert_eq!(res.rule, "git-log");
        assert!(res
            .output
            .contains("01234567 (HEAD -> main) feat: add rtk compressor"));
        assert!(res.output.contains("fedcba98 fix: edge case"));
        assert!(!res.output.contains("Signed-off-by"));
        assert!(!res.output.contains("Detailed body paragraph"));
    }

    #[test]
    fn filter_bun_test_collapses_passes_and_preserves_failures() {
        let mut raw = String::from("bun test v1.2.0\n");
        for i in 0..50 {
            raw.push_str(&format!("(pass) suite > test case {i} [0.10ms]\n"));
        }
        raw.push_str(
            "(fail) suite > critical assertion [1.50ms]\n\
             error: expect(received).toBe(expected)\n\
             Expected: 42\n\
             Received: 7\n\
                 at /app/tests/math.test.ts:18:9\n\
             \n\
             50 pass\n\
             1 fail\n",
        );

        let res = compress_output("bun test", &raw, 0);
        assert_eq!(res.family, "test");
        assert_eq!(res.rule, "test");
        assert!(res.output.contains("50 passing lines collapsed"));
        assert!(!res.output.contains("(pass) suite > test case 0"));
        assert!(res.output.contains("(fail) suite > critical assertion"));
        assert!(res.output.contains("Expected: 42"));
        assert!(res.output.contains("Received: 7"));
        assert!(res.output.contains("at /app/tests/math.test.ts:18:9"));
        assert!(res.output.contains("1 fail"));
    }

    #[test]
    fn filter_bun_install_collapses_chatter_preserves_summary_and_warnings() {
        let raw = "\
Resolving dependencies
Downloading foo@1.0.0
Downloading bar@2.0.0
Extracting tarballs
warn: peer dependency react@18 not satisfied
Saved lockfile
42 packages installed [312.00ms]
";
        let res = compress_output("bun install", raw, 0);
        assert_eq!(res.family, "install");
        assert!(res.output.contains("collapsed 5 resolution/download lines"));
        assert!(res.output.contains("warn: peer dependency react@18 not satisfied"));
        assert!(res.output.contains("42 packages installed"));
    }

    #[test]
    fn filter_tsc_groups_and_deduplicates_errors() {
        let raw = "\
src/app.ts(10,5): error TS2304: Cannot find name 'foo'.
src/app.ts(22,9): error TS2304: Cannot find name 'foo'.
src/app.ts(35,3): error TS2322: Type 'string' is not assignable to type 'number'.
src/util.ts(4,1): error TS1005: ';' expected.
Found 4 errors in 2 files.
";
        let res = compress_output("tsc --noEmit", raw, 0);
        assert_eq!(res.family, "lint");
        assert!(res.output.contains("src/app.ts (3 diagnostic(s)):"));
        assert!(res.output.contains("Cannot find name 'foo'. (x2)"));
        assert!(res.output.contains("10:5:"));
        assert!(res.output.contains("src/util.ts (1 diagnostic(s)):"));
        assert!(res.output.contains("Found 4 errors in 2 files."));
    }

    #[test]
    fn filter_search_rg_and_ls_caps_and_groups() {
        let mut rg_raw = String::new();
        for i in 1..=30 {
            rg_raw.push_str(&format!("src/lib.rs:{i}:let x_{i} = match_{i};\n"));
        }
        let rg_res = compress_output("rg match", &rg_raw, 0);
        assert_eq!(rg_res.family, "search");
        assert!(rg_res.output.contains("src/lib.rs (30 matches):"));
        assert!(rg_res.output.contains("... (+15 more)"));

        let mut ls_raw = String::new();
        for i in 0..140 {
            ls_raw.push_str(&format!("file_{i:03}.txt\n"));
        }
        let ls_res = compress_output("ls -1", &ls_raw, 0);
        assert_eq!(ls_res.family, "search");
        assert!(ls_res.output.contains("... (+40 more)"));
    }

    #[test]
    fn filter_other_collapses_duplicate_lines_and_pretty_json() {
        let mut log_raw = String::new();
        for _ in 0..10 {
            log_raw.push_str("INFO heartbeat check passed successfully\n");
        }
        log_raw.push_str("ERROR database timeout\n");
        let log_res = compress_output("tail -f app.log", &log_raw, 0);
        assert_eq!(log_res.family, "other");
        assert!(log_res
            .output
            .contains("INFO heartbeat check passed successfully (repeated 10x)"));
        assert!(log_res.output.contains("ERROR database timeout"));

        let pretty_json = serde_json::to_string_pretty(&json!({
            "items": (0..30).map(|i| json!({"id": i, "name": format!("item-{i}")})).collect::<Vec<_>>()
        }))
        .unwrap();
        let json_res = compress_output("curl https://api.example.com", &pretty_json, 0);
        assert!(json_res.compressed_chars < json_res.raw_chars);
        assert!(!json_res.output.contains('\n'));
    }

    #[test]
    fn one_megabyte_multibyte_utf8_enforces_max_chars_without_panic() {
        let unit = "Café résumé naïve 🚀🔥✨ — ligne de test numéro ";
        let mut big = String::with_capacity(1_100_000);
        let mut idx = 0usize;
        while big.len() < 1_050_000 {
            big.push_str(unit);
            big.push_str(&idx.to_string());
            big.push('\n');
            idx += 1;
        }
        assert!(big.len() > 1_000_000);

        let res_default = compress_output("cat huge.txt", &big, 0);
        assert!(res_default.compressed_chars <= DEFAULT_MAX_CHARS);
        assert!(res_default.output.contains("[RTK truncated "));
        assert!(res_default.output.contains("Café résumé"));

        let res_small = compress_output("cat huge.txt", &big, 500);
        assert!(res_small.compressed_chars <= 500);

        let res_tiny = compress_output("cat huge.txt", &big, 25);
        assert!(res_tiny.compressed_chars <= 25);
    }

    #[test]
    fn cargo_test_and_pytest_preserve_failures() {
        let cargo_raw = "\
running 3 tests
test a::ok_one ... ok
test a::ok_two ... ok
test a::boom ... FAILED

failures:

---- a::boom stdout ----
thread 'a::boom' panicked at src/lib.rs:42:5:
assertion `left == right` failed
  left: 1
 right: 2

failures:
    a::boom

test result: FAILED. 2 passed; 1 failed; 0 ignored; 0 measured; 0 filtered out
";
        let cargo_res = compress_output("cargo test", cargo_raw, 0);
        assert_eq!(cargo_res.family, "test");
        assert!(cargo_res.output.contains("2 passing lines collapsed"));
        assert!(!cargo_res.output.contains("test a::ok_one ... ok"));
        assert!(cargo_res.output.contains("test a::boom ... FAILED"));
        assert!(cargo_res.output.contains("panicked at src/lib.rs:42:5"));
        assert!(cargo_res.output.contains("right: 2"));
        assert!(cargo_res.output.contains("test result: FAILED"));

        let pytest_raw = "\
test_api.py::test_health PASSED
test_api.py::test_auth PASSED
test_api.py::test_create FAILED
=== FAILURES ===
_________________________________ test_create _________________________________
    def test_create():
>       assert 201 == 500
E       assert 201 == 500
test_api.py:19: AssertionError
=== short test summary info ===
FAILED test_api.py::test_create - assert 201 == 500
=== 1 failed, 2 passed in 0.21s ===
";
        let pytest_res = compress_output("pytest -q", pytest_raw, 0);
        assert_eq!(pytest_res.family, "test");
        assert!(pytest_res.output.contains("2 passing lines collapsed"));
        assert!(!pytest_res.output.contains("test_health PASSED"));
        assert!(pytest_res.output.contains("assert 201 == 500"));
        assert!(pytest_res.output.contains("test_api.py:19: AssertionError"));
    }

    #[test]
    fn stats_store_persistence_and_unwritable_path_safety() {
        let dir = std::env::temp_dir().join(format!("vibearbor-rtk-persist-{}", std::process::id()));
        let _ = fs::create_dir_all(&dir);
        let stats_path = dir.join("stats.json");

        let mut store = StatsStore {
            stats: RtkStats::new(),
            stats_path: Some(stats_path.clone()),
            loaded_path: None,
        };
        store.stats.record("git", 1000, 200, 200);
        store.save_best_effort(&stats_path);
        assert!(stats_path.exists());

        let mut reloaded = StatsStore {
            stats: RtkStats::new(),
            stats_path: Some(stats_path.clone()),
            loaded_path: None,
        };
        reloaded.load_if_needed(&stats_path);
        assert_eq!(reloaded.stats.commands_filtered, 1);
        assert_eq!(reloaded.stats.raw_chars, 1000);
        assert_eq!(reloaded.stats.compressed_chars, 200);
        assert_eq!(reloaded.stats.categories["git"].commands, 1);

        // Best-effort save to unwritable path must never panic.
        reloaded.save_best_effort(Path::new("/dev/null/impossible/stats.json"));

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn filter_test_output_keeps_indented_pass_and_summary_inside_failure_block() {
        let vitest_raw = "\
✓ outer passing test
✗ outer failing test
  AssertionError: expected diff
  - expected
  + received
  ✓ inner line
  Time: 10ms
  trailing failure detail
Tests  1 failed | 1 passed
Time:  25ms
";
        let res = compress_output("vitest run", vitest_raw, 0);
        assert_eq!(res.family, "test");
        assert!(res.output.contains("1 passing lines collapsed"));
        assert!(res.output.contains("✗ outer failing test"));
        assert!(res.output.contains("  ✓ inner line"));
        assert!(res.output.contains("  Time: 10ms"));
        assert!(res.output.contains("  trailing failure detail"));
        assert!(res.output.contains("Tests  1 failed | 1 passed"));

        let cargo_stdout_raw = "\
test ok_case ... ok
test boom_case ... FAILED

failures:

---- boom_case stdout ----
  ✓ inner line
✓ unindented captured line
  Time: 10ms
Time: 10ms
thread 'boom_case' panicked at src/lib.rs:9:1:
boom

failures:
    boom_case

test result: FAILED. 1 passed; 1 failed; 0 ignored; 0 measured; 0 filtered out
";
        let cargo_res = compress_output("cargo test", cargo_stdout_raw, 0);
        assert_eq!(cargo_res.family, "test");
        assert!(cargo_res.output.contains("1 passing lines collapsed"));
        assert!(cargo_res.output.contains("---- boom_case stdout ----"));
        assert!(cargo_res.output.contains("  ✓ inner line"));
        assert!(cargo_res.output.contains("✓ unindented captured line"));
        assert!(cargo_res.output.contains("  Time: 10ms"));
        assert!(cargo_res.output.contains("Time: 10ms"));
        assert!(cargo_res.output.contains("test result: FAILED"));
    }
}
