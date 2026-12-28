//! Worktree root confinement and protected internal DB guard.

use std::ffi::OsStr;
use std::fs;
use std::path::{Component, Path, PathBuf};

pub fn is_protected_db_path(path: &Path) -> bool {
    let comps: Vec<_> = path.components().collect();
    comps.windows(2).any(|w| {
        w[0].as_os_str() == OsStr::new("VibeArborInternal.noindex")
            && w[1].as_os_str() == OsStr::new("db")
    })
}

/// Canonicalizes `worktree_root` and ensures it exists, is a directory,
/// and does not point inside `VibeArborInternal.noindex/db`.
pub fn resolve_worktree_root(worktree_root: &str) -> Result<PathBuf, String> {
    if worktree_root.trim().is_empty() {
        return Err("worktree_root must not be empty".to_string());
    }
    let raw = Path::new(worktree_root);
    let canon = fs::canonicalize(raw)
        .map_err(|e| format!("invalid worktree_root '{}': {e}", raw.display()))?;
    if !canon.is_dir() {
        return Err(format!(
            "worktree_root '{}' is not a directory",
            canon.display()
        ));
    }
    if is_protected_db_path(&canon) {
        return Err("Access denied: protected internal database directory".to_string());
    }
    Ok(canon)
}

/// Resolves `relative_path` strictly inside `worktree_root`, resolving existing
/// prefixes left-to-right so symlinks and `..` cannot escape `worktree_root`,
/// and blocking `VibeArborInternal.noindex/db`.
pub fn resolve_worktree_path(
    worktree_root: &str,
    relative_path: &str,
) -> Result<(PathBuf, PathBuf), String> {
    let canon_root = resolve_worktree_root(worktree_root)?;
    if relative_path.trim().is_empty() {
        return Err("relative_path must not be empty".to_string());
    }
    let rel = Path::new(relative_path);
    if rel.is_absolute() {
        return Err(format!(
            "Access denied: absolute path not allowed outside worktree: {relative_path}"
        ));
    }

    let candidate = canon_root.join(rel);
    let resolved = resolve_with_symlinks(&candidate)?;

    if !resolved.starts_with(&canon_root) {
        return Err(format!(
            "Access denied: path escapes worktree root: {relative_path}"
        ));
    }
    if is_protected_db_path(&resolved) {
        return Err(format!(
            "Access denied: protected internal database directory: {relative_path}"
        ));
    }

    Ok((canon_root, resolved))
}

fn resolve_with_symlinks(candidate: &Path) -> Result<PathBuf, String> {
    let mut resolved = PathBuf::new();
    let mut missing_depth = 0usize;

    for comp in candidate.components() {
        match comp {
            Component::Prefix(p) => resolved.push(p.as_os_str()),
            Component::RootDir => resolved.push(Component::RootDir.as_os_str()),
            Component::CurDir => {}
            Component::ParentDir => {
                if missing_depth > 0 {
                    missing_depth -= 1;
                } else if let Ok(canon) = fs::canonicalize(&resolved) {
                    resolved = canon;
                }
                if !resolved.pop() {
                    return Err("Access denied: path escapes worktree root".to_string());
                }
                if resolved.as_os_str().is_empty() {
                    resolved.push(Component::RootDir.as_os_str());
                }
            }
            Component::Normal(name) => {
                resolved.push(name);
                if missing_depth > 0 {
                    missing_depth += 1;
                } else {
                    match fs::symlink_metadata(&resolved) {
                        Ok(meta) => {
                            if let Ok(canon) = fs::canonicalize(&resolved) {
                                resolved = canon;
                            } else if meta.file_type().is_symlink() {
                                return Err(
                                    "Access denied: broken symbolic link inside path".to_string()
                                );
                            }
                        }
                        Err(_) => {
                            missing_depth = 1;
                        }
                    }
                }
            }
        }
    }

    Ok(resolved)
}
