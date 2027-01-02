//! Sandbox path confinement and protected internal DB guard.

use std::collections::BTreeMap;
use std::ffi::OsStr;
use std::fs;
use std::path::{Component, Path, PathBuf};

#[derive(Debug, Clone)]
pub struct SandboxPolicy {
    pub root: PathBuf,
    pub protected_db_dirs: Vec<PathBuf>,
}

impl SandboxPolicy {
    pub fn from_session_init(initial_cwd: &Path, env: &BTreeMap<String, String>) -> Self {
        let root = derive_sandbox_root(initial_cwd, env);
        let mut protected_db_dirs = vec![canonicalize_or_normalize(
            &root.join("VibeArborInternal.noindex").join("db"),
        )];
        if root.file_name() == Some(OsStr::new("VibeArborInternal.noindex")) {
            protected_db_dirs.push(canonicalize_or_normalize(&root.join("db")));
        }
        Self {
            root,
            protected_db_dirs,
        }
    }

    pub fn is_protected_db_path(&self, resolved: &Path) -> bool {
        if self
            .protected_db_dirs
            .iter()
            .any(|db| resolved.starts_with(db))
        {
            return true;
        }
        // Also guard any `VibeArborInternal.noindex/db` path segment inside the sandbox.
        let comps: Vec<_> = resolved.components().collect();
        comps.windows(2).any(|w| {
            w[0].as_os_str() == OsStr::new("VibeArborInternal.noindex")
                && w[1].as_os_str() == OsStr::new("db")
        })
    }

    pub fn resolve_path(&self, cwd: &Path, raw: &str) -> Result<PathBuf, String> {
        let raw_path = Path::new(raw);
        let candidate = if raw_path.is_absolute() {
            raw_path.to_path_buf()
        } else {
            cwd.join(raw_path)
        };

        let resolved = resolve_with_symlinks(&candidate)?;

        if !resolved.starts_with(&self.root) {
            return Err(format!(
                "Access denied: path outside VibeArbor sandbox: {raw}"
            ));
        }

        if self.is_protected_db_path(&resolved) {
            return Err(format!(
                "Access denied: protected internal database directory: {raw}"
            ));
        }

        Ok(resolved)
    }

    pub fn is_protected_git_hooks_path(&self, resolved: &Path) -> bool {
        let comps: Vec<_> = resolved.components().collect();
        if comps.windows(2).any(|w| {
            w[0].as_os_str()
                .to_string_lossy()
                .eq_ignore_ascii_case(".git")
                && w[1]
                    .as_os_str()
                    .to_string_lossy()
                    .eq_ignore_ascii_case("hooks")
        }) {
            return true;
        }
        let hooks_dir = canonicalize_or_normalize(&self.root)
            .join(".git")
            .join("hooks");
        let hooks_comps: Vec<_> = hooks_dir.components().collect();
        comps.len() >= hooks_comps.len()
            && comps[..hooks_comps.len()]
                .iter()
                .zip(hooks_comps.iter())
                .all(|(a, b)| {
                    a.as_os_str()
                        .to_string_lossy()
                        .eq_ignore_ascii_case(&b.as_os_str().to_string_lossy())
                })
    }

    pub fn is_protected_git_path(&self, resolved: &Path) -> bool {
        let rel = resolved.strip_prefix(&self.root).unwrap_or(resolved);
        rel.components().any(|c| {
            c.as_os_str()
                .to_string_lossy()
                .eq_ignore_ascii_case(".git")
        })
    }

    pub fn resolve_write_path(&self, cwd: &Path, raw: &str) -> Result<PathBuf, String> {
        let resolved = self.resolve_path(cwd, raw)?;
        if self.is_protected_git_hooks_path(&resolved) {
            return Err("Access denied: writing to .git/hooks is prohibited".to_string());
        }
        if self.is_protected_git_path(&resolved) {
            return Err(
                "Access denied: direct writes to .git are prohibited (use git subcommands)"
                    .to_string(),
            );
        }
        Ok(resolved)
    }
}

fn derive_sandbox_root(initial_cwd: &Path, env: &BTreeMap<String, String>) -> PathBuf {
    if let Some(explicit) = env
        .get("VIBEARBOR_SANDBOX_ROOT")
        .map(String::as_str)
        .filter(|s| !s.trim().is_empty())
    {
        return canonicalize_or_normalize(Path::new(explicit));
    }

    let mut prefix = PathBuf::new();
    for comp in initial_cwd.components() {
        if comp.as_os_str() == OsStr::new("VibeArborInternal.noindex")
            && !prefix.as_os_str().is_empty()
        {
            return canonicalize_or_normalize(&prefix);
        }
        prefix.push(comp);
    }

    canonicalize_or_normalize(initial_cwd)
}

/// Canonicalizes `path` if it exists, or resolves the deepest existing ancestor
/// and appends the remaining normalized components.
pub fn canonicalize_or_normalize(path: &Path) -> PathBuf {
    resolve_with_symlinks(path).unwrap_or_else(|_| normalize_lexical(path))
}

fn resolve_with_symlinks(candidate: &Path) -> Result<PathBuf, String> {
    let mut resolved = PathBuf::new();
    let mut tail_mode = false;

    for comp in candidate.components() {
        match comp {
            Component::Prefix(p) => resolved.push(p.as_os_str()),
            Component::RootDir => resolved.push(Component::RootDir.as_os_str()),
            Component::CurDir => {}
            Component::ParentDir => {
                if !tail_mode {
                    if let Ok(canon) = fs::canonicalize(&resolved) {
                        resolved = canon;
                    }
                }
                if !resolved.pop() {
                    return Err("Access denied: path outside VibeArbor sandbox".to_string());
                }
                if resolved.as_os_str().is_empty() {
                    resolved.push(Component::RootDir.as_os_str());
                }
            }
            Component::Normal(name) => {
                resolved.push(name);
                if !tail_mode {
                    match fs::symlink_metadata(&resolved) {
                        Ok(meta) => {
                            if let Ok(canon) = fs::canonicalize(&resolved) {
                                resolved = canon;
                            } else if meta.file_type().is_symlink() {
                                // Broken symlink: inspect link target so it cannot point outside.
                                if let Ok(target) = fs::read_link(&resolved) {
                                    let next = if target.is_absolute() {
                                        target
                                    } else {
                                        resolved
                                            .parent()
                                            .unwrap_or_else(|| Path::new("/"))
                                            .join(target)
                                    };
                                    resolved = normalize_lexical(&next);
                                    tail_mode = true;
                                } else {
                                    return Err(
                                        "Access denied: unreadable symbolic link".to_string()
                                    );
                                }
                            }
                        }
                        Err(_) => {
                            // Nearest existing parent has already been canonicalized;
                            // continue lexically for non-existent destination components.
                            tail_mode = true;
                        }
                    }
                }
            }
        }
    }

    Ok(resolved)
}

fn normalize_lexical(path: &Path) -> PathBuf {
    let mut stack: Vec<Component<'_>> = Vec::new();
    for comp in path.components() {
        match comp {
            Component::CurDir => {}
            Component::ParentDir => {
                if let Some(last) = stack.last() {
                    if !matches!(last, Component::RootDir | Component::ParentDir) {
                        stack.pop();
                    }
                }
            }
            other => stack.push(other),
        }
    }
    if stack.is_empty() {
        PathBuf::from("/")
    } else {
        stack.iter().collect()
    }
}
