//! Pure-Rust `.gitignore`-aware recursive directory walker for `rg`.

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};

use crate::regex_engine::{glob_match, glob_match_path};
use crate::sandbox::SandboxPolicy;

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
        // Unescape leading `\ ` or `\#` or `\!`.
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
            if self.pattern.starts_with("**/") {
                let tail = &self.pattern[3..];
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

#[derive(Debug, Clone)]
pub struct GlobFilter {
    pub pattern: String,
    pub negated: bool,
}

impl GlobFilter {
    pub fn parse(raw: &str) -> Self {
        if let Some(rest) = raw.strip_prefix('!') {
            Self {
                pattern: rest.to_string(),
                negated: true,
            }
        } else {
            Self {
                pattern: raw.to_string(),
                negated: false,
            }
        }
    }

    fn matches(&self, rel_path: &str, file_name: &str) -> bool {
        if self.pattern.contains('/') {
            glob_match_path(&self.pattern, rel_path)
        } else {
            glob_match(&self.pattern, file_name)
        }
    }
}

pub fn should_include_with_globs(filters: &[GlobFilter], rel_path: &str, file_name: &str) -> bool {
    if filters.is_empty() {
        return true;
    }
    let has_positive = filters.iter().any(|f| !f.negated);
    let mut included = !has_positive;
    for filter in filters {
        if filter.matches(rel_path, file_name) {
            included = !filter.negated;
        }
    }
    included
}

fn load_gitignore_rules(dir: &Path) -> Vec<IgnoreRule> {
    let gitignore_path = dir.join(".gitignore");
    let Ok(bytes) = crate::output::read_file_bounded(&gitignore_path, crate::output::MAX_PATTERN_FILE_BYTES) else {
        return Vec::new();
    };
    let contents = String::from_utf8_lossy(&bytes);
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

#[derive(Debug, Clone, Copy, Default)]
pub struct WalkOptions {
    pub include_hidden: bool,
    pub no_ignore: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WalkStop {
    Interrupted,
    Stopped,
}

/// Streams files under `roots` in deterministic sorted order per directory without collecting a
/// global path list, strictly enforcing sandbox, `.git`, and symlink exclusions.
pub fn walk_files_streaming<F>(
    roots: &[PathBuf],
    display_prefixes: &[PathBuf],
    globs: &[GlobFilter],
    opts: WalkOptions,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
    mut on_file: F,
) -> Result<(), WalkStop>
where
    F: FnMut(PathBuf, String) -> Result<(), WalkStop>,
{
    for (root, display_root) in roots.iter().zip(display_prefixes.iter()) {
        if interrupt_flag.load(Ordering::SeqCst) {
            return Err(WalkStop::Interrupted);
        }
        if !root.starts_with(&sandbox.root) || sandbox.is_protected_db_path(root) {
            continue;
        }
        let rel_root = root.strip_prefix(&sandbox.root).unwrap_or(root);
        if rel_root
            .components()
            .any(|c| c.as_os_str().to_string_lossy().eq_ignore_ascii_case(".git"))
        {
            continue;
        }
        if fs::symlink_metadata(root).is_ok_and(|m| m.file_type().is_symlink()) {
            continue;
        }
        if root.is_file() {
            let file_name = root
                .file_name()
                .map(|n| n.to_string_lossy().into_owned())
                .unwrap_or_default();
            let display = display_root.to_string_lossy().into_owned();
            if should_include_with_globs(globs, &display, &file_name) {
                on_file(root.clone(), display)?;
            }
            continue;
        }
        if root.is_dir() {
            let mut rules = Vec::new();
            if !opts.no_ignore {
                // Load ancestor .gitignore files up to `sandbox.root` (in outer-to-inner order).
                let mut ancestors: Vec<&Path> = root
                    .ancestors()
                    .take_while(|anc| anc.starts_with(&sandbox.root))
                    .collect();
                ancestors.reverse();
                for anc in ancestors {
                    if anc != root && anc.join(".gitignore").is_file() {
                        rules.extend(load_gitignore_rules(anc));
                    }
                }
            }
            walk_dir_streaming(
                root,
                root,
                display_root,
                &mut rules,
                globs,
                opts,
                sandbox,
                interrupt_flag,
                &mut on_file,
            )?;
        }
    }

    Ok(())
}

/// Walks `roots` with explicit traversal options while strictly enforcing sandbox, `.git`, and symlink exclusions.
#[allow(dead_code)]
pub fn walk_files_with_options(
    roots: &[PathBuf],
    display_prefixes: &[PathBuf],
    globs: &[GlobFilter],
    opts: WalkOptions,
    sandbox: &SandboxPolicy,
    interrupt_flag: &AtomicBool,
) -> Result<Vec<(PathBuf, String)>, &'static str> {
    let mut results = Vec::new();
    match walk_files_streaming(
        roots,
        display_prefixes,
        globs,
        opts,
        sandbox,
        interrupt_flag,
        |path, display| {
            results.push((path, display));
            Ok(())
        },
    ) {
        Ok(()) => Ok(results),
        Err(WalkStop::Interrupted) => Err("Interrupted"),
        Err(WalkStop::Stopped) => Ok(results),
    }
}

#[allow(clippy::too_many_arguments)]
fn walk_dir_streaming<F>(
    base_root: &Path,
    dir: &Path,
    display_root: &Path,
    rules: &mut Vec<IgnoreRule>,
    globs: &[GlobFilter],
    opts: WalkOptions,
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

    let prev_len = rules.len();
    if !opts.no_ignore {
        rules.extend(load_gitignore_rules(dir));
    }

    let Ok(entries) = fs::read_dir(dir) else {
        rules.truncate(prev_len);
        return Ok(());
    };

    let mut sorted_entries: Vec<_> = entries.filter_map(Result::ok).collect();
    sorted_entries.sort_by_key(|e| e.file_name());

    for entry in sorted_entries {
        if interrupt_flag.load(Ordering::SeqCst) {
            rules.truncate(prev_len);
            return Err(WalkStop::Interrupted);
        }

        let file_name = entry.file_name();
        let name_str = file_name.to_string_lossy();

        // Security invariant: ALWAYS skip `.git` even with `--hidden` / `-u`.
        if name_str.eq_ignore_ascii_case(".git") {
            continue;
        }
        if !opts.include_hidden && name_str.starts_with('.') {
            continue;
        }

        let path = entry.path();
        if !path.starts_with(&sandbox.root) || sandbox.is_protected_db_path(&path) {
            continue;
        }
        let Ok(ft) = entry.file_type() else {
            continue;
        };
        if ft.is_symlink() {
            continue;
        }
        let is_dir = ft.is_dir();

        if !opts.no_ignore && is_ignored(rules, &path, is_dir) {
            continue;
        }

        if is_dir {
            if let Err(stop) = walk_dir_streaming(
                base_root,
                &path,
                display_root,
                rules,
                globs,
                opts,
                sandbox,
                interrupt_flag,
                on_file,
            ) {
                rules.truncate(prev_len);
                return Err(stop);
            }
        } else if ft.is_file() {
            let rel = path.strip_prefix(base_root).unwrap_or(&path);
            let rel_str = rel.to_string_lossy().replace('\\', "/");
            if should_include_with_globs(globs, &rel_str, &name_str) {
                let display = if display_root == Path::new(".") {
                    rel_str
                } else {
                    display_root.join(rel).to_string_lossy().replace('\\', "/")
                };
                if let Err(stop) = on_file(path, display) {
                    rules.truncate(prev_len);
                    return Err(stop);
                }
            }
        }
    }

    rules.truncate(prev_len);
    Ok(())
}
