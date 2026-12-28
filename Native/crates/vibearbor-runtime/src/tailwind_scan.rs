//! Pure-Rust `.gitignore`-aware Tailwind CSS candidate scanner with `@source` support.

use std::collections::{BTreeSet, HashSet};
use std::fs::{self, File};
use std::io::Read;
use std::path::{Component, Path, PathBuf};

const MAX_FILE_BYTES: u64 = 2 * 1024 * 1024; // 2 MiB
const BINARY_PROBE_BYTES: usize = 8192;

const ALLOWED_EXTENSIONS: &[&str] = &[
    "ts", "tsx", "js", "jsx", "mjs", "mts", "html", "css", "mdx", "md",
];

const SKIPPED_DIRS: &[&str] = &["node_modules", ".git", "dist", "build"];

/// Scans `root_dir` (or only `changed_paths_json` when non-null/non-empty)
/// and returns a JSON array of sorted unique Tailwind candidate strings.
pub fn scan_tailwind_candidates(root_dir: &Path, changed_paths_json: Option<&str>) -> String {
    match scan_impl(root_dir, changed_paths_json) {
        Ok(candidates) => serde_json::to_string(&candidates).unwrap_or_else(|_| "[]".to_string()),
        Err(err) => serde_json::json!({ "error": err }).to_string(),
    }
}

fn scan_impl(root_dir: &Path, changed_paths_json: Option<&str>) -> Result<Vec<String>, String> {
    if root_dir.as_os_str().is_empty() {
        return Err("root_dir must not be empty".to_string());
    }
    let canon_root = fs::canonicalize(root_dir)
        .map_err(|e| format!("failed to canonicalize root_dir '{}': {e}", root_dir.display()))?;
    if !canon_root.is_dir() {
        return Err(format!("root_dir '{}' is not a directory", root_dir.display()));
    }

    let mut candidates = BTreeSet::new();
    let mut visited_files: HashSet<PathBuf> = HashSet::new();

    if let Some(raw_changed) = changed_paths_json.map(str::trim).filter(|s| !s.is_empty()) {
        let paths: Vec<String> = serde_json::from_str(raw_changed)
            .map_err(|e| format!("invalid changed_paths_json: {e}"))?;

        for raw in paths {
            let candidate_path = {
                let p = Path::new(&raw);
                if p.is_absolute() {
                    p.to_path_buf()
                } else {
                    canon_root.join(p)
                }
            };
            let Ok(meta) = fs::symlink_metadata(&candidate_path) else {
                continue;
            };
            if meta.file_type().is_symlink() || !meta.is_file() {
                continue;
            }
            let Ok(canon_file) = fs::canonicalize(&candidate_path) else {
                continue;
            };
            if !canon_file.starts_with(&canon_root) || is_inside_skipped_dir(&canon_file, &canon_root) {
                continue;
            }
            if has_allowed_extension(&canon_file) && visited_files.insert(canon_file.clone()) {
                let mut extra_sources = Vec::new();
                scan_single_file(&canon_file, &mut candidates, &mut extra_sources);
                process_extra_sources(
                    &canon_root,
                    &extra_sources,
                    &mut visited_files,
                    &mut candidates,
                );
            }
        }

        return Ok(candidates.into_iter().collect());
    }

    let mut rules = Vec::new();
    let mut extra_sources = Vec::new();
    walk_dir_for_candidates(
        &canon_root,
        &canon_root,
        &mut rules,
        &mut visited_files,
        &mut candidates,
        &mut extra_sources,
    );

    if !extra_sources.is_empty() {
        process_extra_sources(&canon_root, &extra_sources, &mut visited_files, &mut candidates);
    }

    Ok(candidates.into_iter().collect())
}

fn process_extra_sources(
    canon_root: &Path,
    extra_sources: &[PathBuf],
    visited_files: &mut HashSet<PathBuf>,
    candidates: &mut BTreeSet<String>,
) {
    let mut queue: Vec<PathBuf> = extra_sources.to_vec();
    let mut seen_dirs: HashSet<PathBuf> = HashSet::new();

    while let Some(src_path) = queue.pop() {
        let Ok(canon_src) = fs::canonicalize(&src_path) else {
            continue;
        };
        if !canon_src.starts_with(canon_root) || is_inside_skipped_dir(&canon_src, canon_root) {
            continue;
        }
        if canon_src.is_file() {
            if has_allowed_extension(&canon_src) && visited_files.insert(canon_src.clone()) {
                let mut nested = Vec::new();
                scan_single_file(&canon_src, candidates, &mut nested);
                queue.extend(nested);
            }
        } else if canon_src.is_dir() && seen_dirs.insert(canon_src.clone()) {
            let mut rules = Vec::new();
            let mut nested = Vec::new();
            walk_dir_for_candidates(
                canon_root,
                &canon_src,
                &mut rules,
                visited_files,
                candidates,
                &mut nested,
            );
            queue.extend(nested);
        }
    }
}

fn is_inside_skipped_dir(path: &Path, root: &Path) -> bool {
    let Ok(rel) = path.strip_prefix(root) else {
        return false;
    };
    let parent = rel.parent().unwrap_or_else(|| Path::new(""));
    for comp in parent.components() {
        if let Component::Normal(name) = comp {
            let s = name.to_string_lossy();
            if SKIPPED_DIRS.iter().any(|&skip| s == skip) || s.starts_with('.') {
                return true;
            }
        }
    }
    false
}

fn has_allowed_extension(path: &Path) -> bool {
    path.extension()
        .and_then(|e| e.to_str())
        .is_some_and(|ext| {
            let lower = ext.to_ascii_lowercase();
            ALLOWED_EXTENSIONS.contains(&lower.as_str())
        })
}

fn is_css_file(path: &Path) -> bool {
    path.extension()
        .and_then(|e| e.to_str())
        .is_some_and(|ext| ext.eq_ignore_ascii_case("css"))
}

fn walk_dir_for_candidates(
    canon_root: &Path,
    dir: &Path,
    rules: &mut Vec<IgnoreRule>,
    visited_files: &mut HashSet<PathBuf>,
    candidates: &mut BTreeSet<String>,
    extra_sources: &mut Vec<PathBuf>,
) {
    let prev_len = rules.len();
    rules.extend(load_gitignore_rules(dir));

    let Ok(entries) = fs::read_dir(dir) else {
        rules.truncate(prev_len);
        return;
    };

    let mut sorted: Vec<_> = entries.filter_map(Result::ok).collect();
    sorted.sort_by_key(|e| e.file_name());

    for entry in sorted {
        let file_name = entry.file_name();
        let name_str = file_name.to_string_lossy();

        if name_str.starts_with('.') || SKIPPED_DIRS.iter().any(|&s| name_str == s) {
            continue;
        }

        let Ok(ft) = entry.file_type() else {
            continue;
        };
        if ft.is_symlink() {
            continue;
        }

        let path = entry.path();
        let is_dir = ft.is_dir();

        if is_ignored(rules, &path, is_dir) {
            continue;
        }

        if is_dir {
            walk_dir_for_candidates(
                canon_root,
                &path,
                rules,
                visited_files,
                candidates,
                extra_sources,
            );
        } else if ft.is_file() && has_allowed_extension(&path) {
            if let Ok(canon_file) = fs::canonicalize(&path) {
                if canon_file.starts_with(canon_root) && visited_files.insert(canon_file.clone()) {
                    scan_single_file(&canon_file, candidates, extra_sources);
                }
            }
        }
    }

    rules.truncate(prev_len);
}

fn scan_single_file(
    path: &Path,
    candidates: &mut BTreeSet<String>,
    extra_sources: &mut Vec<PathBuf>,
) {
    let Ok(meta) = fs::metadata(path) else {
        return;
    };
    if meta.len() > MAX_FILE_BYTES || meta.len() == 0 {
        return;
    }

    let Ok(mut file) = File::open(path) else {
        return;
    };
    let mut bytes = Vec::with_capacity(meta.len().min(MAX_FILE_BYTES) as usize);
    if file.read_to_end(&mut bytes).is_err() {
        return;
    }

    let probe_len = bytes.len().min(BINARY_PROBE_BYTES);
    if bytes[..probe_len].contains(&0) {
        return;
    }

    let Ok(text) = std::str::from_utf8(&bytes) else {
        return;
    };

    if is_css_file(path) {
        if let Some(css_dir) = path.parent() {
            extract_css_at_sources(text, css_dir, extra_sources);
        }
    }

    extract_candidates_from_text(text, candidates);
}

fn resolve_at_source_path(css_dir: &Path, raw_pattern: &str) -> PathBuf {
    let Some(glob_idx) = raw_pattern.find(['*', '?', '[', '{']) else {
        return css_dir.join(raw_pattern);
    };
    let before_glob = &raw_pattern[..glob_idx];
    let static_dir = match before_glob.rfind('/') {
        Some(0) => "/",
        Some(slash_idx) => &before_glob[..slash_idx],
        None => ".",
    };
    css_dir.join(static_dir)
}

fn extract_css_at_sources(css_text: &str, css_dir: &Path, out: &mut Vec<PathBuf>) {
    for line in css_text.lines() {
        let trimmed = line.trim();
        let Some(rest) = trimmed.strip_prefix("@source") else {
            continue;
        };
        if !rest.starts_with(char::is_whitespace) {
            continue;
        }
        let arg = rest.trim().trim_end_matches(';').trim();
        // Skip negated `@source not "..."` directives.
        if arg.starts_with("not ") || arg.starts_with("not\t") {
            continue;
        }
        let unquoted = if (arg.starts_with('"') && arg.ends_with('"') && arg.len() >= 2)
            || (arg.starts_with('\'') && arg.ends_with('\'') && arg.len() >= 2)
        {
            &arg[1..arg.len() - 1]
        } else {
            continue;
        };
        if !unquoted.is_empty() && !unquoted.contains('\0') {
            out.push(resolve_at_source_path(css_dir, unquoted));
        }
    }
}

/// Tokenizes Tailwind utility candidates from source text, preserving `[...]` arbitrary values
/// and Tailwind v4 `-(...)` / `:(...)` balanced parentheses.
pub fn extract_candidates_from_text(text: &str, out: &mut BTreeSet<String>) {
    let bytes = text.as_bytes();
    let len = bytes.len();
    let mut i = 0;

    while i < len {
        // Skip top-level delimiters.
        while i < len && is_outer_delimiter(bytes[i]) {
            i += 1;
        }
        if i >= len {
            break;
        }

        let start = i;
        let mut bracket_depth: usize = 0;
        let mut paren_depth: usize = 0;
        let mut invalid_group = false;

        while i < len {
            let b = bytes[i];
            if b == b'[' {
                bracket_depth += 1;
                i += 1;
            } else if b == b']' {
                if bracket_depth == 0 {
                    break;
                }
                bracket_depth -= 1;
                i += 1;
            } else if b == b'(' {
                if bracket_depth > 0
                    || paren_depth > 0
                    || (i > start && matches!(bytes[i - 1], b'-' | b':'))
                {
                    paren_depth += 1;
                    i += 1;
                } else {
                    break;
                }
            } else if b == b')' {
                if paren_depth > 0 {
                    paren_depth -= 1;
                    i += 1;
                } else {
                    break;
                }
            } else if bracket_depth > 0 || paren_depth > 0 {
                // Inside `[...]` or `(...)`, whitespace/newlines break malformed groups;
                // quotes are only allowed inside `[...(...)]` (e.g. `bg-[url('a.png')]`).
                if b.is_ascii_whitespace() {
                    invalid_group = true;
                    break;
                }
                if (b == b'"' || b == b'\'' || b == b'`')
                    && !(bracket_depth > 0 && paren_depth > 0)
                {
                    invalid_group = true;
                    break;
                }
                i += 1;
            } else if is_outer_delimiter(b) {
                break;
            } else {
                i += 1;
            }
        }

        if !invalid_group && bracket_depth == 0 && paren_depth == 0 && i > start {
            let token = &text[start..i];
            let trimmed = token.trim_end_matches(['.', ':', ';', ',']);
            if is_plausible_candidate(trimmed) {
                out.insert(trimmed.to_string());
            }
        }

        if i == start {
            i += 1;
        }
    }
}

#[inline]
fn is_outer_delimiter(b: u8) -> bool {
    b.is_ascii_whitespace()
        || matches!(
            b,
            b'"' | b'\'' | b'`' | b'<' | b'>' | b';' | b'{' | b'}' | b',' | b'(' | b')'
        )
}

fn is_plausible_candidate(token: &str) -> bool {
    let bytes = token.as_bytes();
    if bytes.len() < 2 || bytes.len() > 128 {
        return false;
    }

    let first = bytes[0];
    if !(first.is_ascii_alphabetic() || matches!(first, b'!' | b'-' | b'@' | b'*')) {
        return false;
    }

    let last = bytes[bytes.len() - 1];
    if matches!(last, b':' | b'=' | b'(' | b'[' | b'-' | b'.') {
        return false;
    }

    if token.contains("//")
        || token.contains("/*")
        || token.contains("*/")
        || token.contains("=>")
        || token.contains("==")
        || token.contains("!=")
        || token.contains("&&")
        || token.contains("||")
        || token.contains("${")
        || token.contains('\\')
    {
        return false;
    }

    let mut has_lower = false;
    let mut bracket_depth: i32 = 0;
    let mut paren_depth: i32 = 0;

    for (idx, &b) in bytes.iter().enumerate() {
        if b.is_ascii_lowercase() {
            has_lower = true;
        }
        match b {
            b'[' => bracket_depth += 1,
            b']' => {
                bracket_depth -= 1;
                if bracket_depth < 0 {
                    return false;
                }
            }
            b'(' => paren_depth += 1,
            b')' => {
                paren_depth -= 1;
                if paren_depth < 0 {
                    return false;
                }
            }
            b'.' if bracket_depth == 0 && paren_depth == 0 => {
                // Outside `[...]` / `(...)`, `.` is only valid in decimal scale utilities like `p-2.5` or `gap-0.5`.
                let prev_digit = idx > 0 && bytes[idx - 1].is_ascii_digit();
                let next_digit = idx + 1 < bytes.len() && bytes[idx + 1].is_ascii_digit();
                if !(prev_digit && next_digit) {
                    return false;
                }
            }
            _ => {}
        }
    }

    has_lower && bracket_depth == 0 && paren_depth == 0
}

// ---------------------------------------------------------------------------
// Pure-Rust `.gitignore` matcher (adapted from `vibearbor-shell/src/gitignore.rs`)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
struct IgnoreRule {
    base_dir: PathBuf,
    pattern: String,
    negated: bool,
    dir_only: bool,
    anchored: bool,
}

impl IgnoreRule {
    fn parse(base_dir: &Path, raw_line: &str) -> Option<Self> {
        let trimmed = raw_line.trim_end_matches(['\r', '\n']);
        if trimmed.is_empty() || trimmed.starts_with('#') {
            return None;
        }
        let mut s = trimmed;
        let mut negated = false;
        if let Some(rest) = s.strip_prefix('!') {
            negated = true;
            s = rest;
        } else if let Some(rest) = s.strip_prefix("\\#") {
            s = rest;
        } else if let Some(rest) = s.strip_prefix("\\!") {
            s = rest;
        }

        let s = s.trim_end();
        if s.is_empty() {
            return None;
        }

        let dir_only = s.ends_with('/');
        let s = s.trim_end_matches('/');
        if s.is_empty() {
            return None;
        }

        let anchored = s.starts_with('/') || s.contains('/');
        let pattern = s.trim_start_matches('/').to_string();

        Some(Self {
            base_dir: base_dir.to_path_buf(),
            pattern,
            negated,
            dir_only,
            anchored,
        })
    }

    fn matches(&self, path: &Path, is_dir: bool) -> bool {
        if self.dir_only && !is_dir {
            return false;
        }
        let Ok(rel) = path.strip_prefix(&self.base_dir) else {
            return false;
        };
        let rel_str = rel.to_string_lossy().replace('\\', "/");
        if rel_str.is_empty() {
            return false;
        }
        if self.anchored {
            if let Some(tail) = self.pattern.strip_prefix("**/") {
                return glob_match_path(&self.pattern, &rel_str) || glob_match_path(tail, &rel_str);
            }
            glob_match_path(&self.pattern, &rel_str)
        } else {
            let file_name = path
                .file_name()
                .map(|n| n.to_string_lossy().into_owned())
                .unwrap_or_default();
            glob_match(&self.pattern, &file_name) || glob_match_path(&self.pattern, &rel_str)
        }
    }
}

fn load_gitignore_rules(dir: &Path) -> Vec<IgnoreRule> {
    let gitignore_path = dir.join(".gitignore");
    let Ok(contents) = fs::read_to_string(&gitignore_path) else {
        return Vec::new();
    };
    contents
        .lines()
        .filter_map(|line| IgnoreRule::parse(dir, line))
        .collect()
}

fn is_ignored(rules: &[IgnoreRule], path: &Path, is_dir: bool) -> bool {
    let mut ignored = false;
    for rule in rules {
        if rule.matches(path, is_dir) {
            ignored = !rule.negated;
        }
    }
    ignored
}

fn glob_match(pattern: &str, text: &str) -> bool {
    let p: Vec<char> = pattern.chars().collect();
    let t: Vec<char> = text.chars().collect();
    glob_chars(&p, &t, false)
}

fn glob_match_path(pattern: &str, path: &str) -> bool {
    let p: Vec<char> = pattern.chars().collect();
    let t: Vec<char> = path.chars().collect();
    glob_chars(&p, &t, true)
}

fn glob_chars(p: &[char], t: &[char], slash_aware: bool) -> bool {
    let (mut pi, mut ti) = (0usize, 0usize);
    let mut star_pi: Option<usize> = None;
    let mut star_ti = 0usize;
    let mut star_double = false;

    while ti < t.len() {
        if pi < p.len() && p[pi] == '*' {
            let is_double = slash_aware && pi + 1 < p.len() && p[pi + 1] == '*';
            if is_double {
                pi += 2;
                if pi < p.len() && p[pi] == '/' {
                    pi += 1;
                }
            } else {
                pi += 1;
            }
            star_pi = Some(pi);
            star_ti = ti;
            star_double = is_double;
        } else if pi < p.len() && p[pi] == '?' && (!slash_aware || t[ti] != '/') {
            pi += 1;
            ti += 1;
        } else if pi < p.len() && p[pi] == t[ti] {
            pi += 1;
            ti += 1;
        } else if let Some(sp) = star_pi {
            if !star_double && slash_aware && t[star_ti] == '/' {
                return false;
            }
            star_ti += 1;
            ti = star_ti;
            pi = sp;
        } else {
            return false;
        }
    }

    while pi < p.len() && p[pi] == '*' {
        pi += 1;
        if slash_aware && pi < p.len() && p[pi] == '/' {
            pi += 1;
        }
    }
    pi == p.len()
}
