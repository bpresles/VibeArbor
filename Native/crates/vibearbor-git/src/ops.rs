use crate::models::{
    GitDiffEntry, GitFileChange, GitFileChangeStatus, GitRepoStatus, GitWorktreeInfo,
};
use git2::{
    BranchType, Delta, Diff, DiffOptions, ErrorCode, Patch, Repository, Status, StatusOptions,
    WorktreeAddOptions, WorktreeLockStatus, WorktreePruneOptions,
};
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[allow(dead_code)]
pub enum DiffMode {
    HeadToWorkdirWithIndex,
    IndexToWorkdir,
    HeadToIndex,
}

pub fn open_repo(path: &Path) -> Result<Repository, String> {
    Repository::discover(path).map_err(|e| {
        format!(
            "failed to open git repository at '{}': {}",
            path.display(),
            e
        )
    })
}

pub fn open_main_repo(repo: &Repository) -> Result<Repository, String> {
    if repo.is_worktree() {
        Repository::open(repo.commondir())
            .map_err(|e| format!("failed to open main repository: {}", e))
    } else {
        Repository::open(repo.path()).map_err(|e| format!("failed to reopen repository: {}", e))
    }
}

pub fn head_info(repo: &Repository) -> (String, Option<String>, bool) {
    let is_detached = repo.head_detached().unwrap_or(false);
    match repo.head() {
        Ok(head) => {
            let oid = head
                .target()
                .or_else(|| head.peel_to_commit().ok().map(|c| c.id()))
                .map(|id| id.to_string());
            let branch = if is_detached {
                "HEAD".to_string()
            } else {
                head.shorthand().unwrap_or("HEAD").to_string()
            };
            (branch, oid, is_detached)
        }
        Err(err) if err.code() == ErrorCode::UnbornBranch => {
            let branch = repo
                .find_reference("HEAD")
                .ok()
                .and_then(|r| r.symbolic_target().ok().flatten().map(ToOwned::to_owned))
                .map(|target| {
                    target
                        .strip_prefix("refs/heads/")
                        .unwrap_or(&target)
                        .to_string()
                })
                .unwrap_or_else(|| "main".to_string());
            (branch, None, false)
        }
        Err(_) => ("HEAD".to_string(), None, is_detached),
    }
}

pub fn repo_status(repo: &Repository) -> Result<GitRepoStatus, String> {
    let (branch, head_oid, is_detached) = head_info(repo);

    let mut opts = StatusOptions::new();
    opts.include_untracked(true)
        .recurse_untracked_dirs(true)
        .renames_head_to_index(true)
        .renames_index_to_workdir(true);

    let statuses = repo
        .statuses(Some(&mut opts))
        .map_err(|e| format!("failed to read repository status: {}", e))?;

    let mut changes = Vec::new();
    for entry in statuses.iter() {
        let st = entry.status();
        if st.is_ignored() {
            continue;
        }

        if st.contains(Status::CONFLICTED) {
            let path = entry.path().ok().unwrap_or_default().to_string();
            changes.push(GitFileChange {
                path,
                status: GitFileChangeStatus::Conflicted,
                staged: false,
            });
            continue;
        }

        if let Some(index_status) = map_index_status(st) {
            let path = entry
                .head_to_index()
                .and_then(|d| d.new_file().path().or_else(|| d.old_file().path()))
                .map(|p| p.to_string_lossy().into_owned())
                .or_else(|| entry.path().ok().map(ToOwned::to_owned))
                .unwrap_or_default();
            changes.push(GitFileChange {
                path,
                status: index_status,
                staged: true,
            });
        }

        if let Some(wt_status) = map_workdir_status(st) {
            let path = entry
                .index_to_workdir()
                .and_then(|d| d.new_file().path().or_else(|| d.old_file().path()))
                .map(|p| p.to_string_lossy().into_owned())
                .or_else(|| entry.path().ok().map(ToOwned::to_owned))
                .unwrap_or_default();
            changes.push(GitFileChange {
                path,
                status: wt_status,
                staged: false,
            });
        }
    }

    Ok(GitRepoStatus {
        branch,
        head_oid,
        is_detached,
        changes,
    })
}

fn map_index_status(st: Status) -> Option<GitFileChangeStatus> {
    if st.contains(Status::INDEX_NEW) {
        Some(GitFileChangeStatus::Added)
    } else if st.contains(Status::INDEX_RENAMED) {
        Some(GitFileChangeStatus::Renamed)
    } else if st.contains(Status::INDEX_DELETED) {
        Some(GitFileChangeStatus::Deleted)
    } else if st.contains(Status::INDEX_MODIFIED) || st.contains(Status::INDEX_TYPECHANGE) {
        Some(GitFileChangeStatus::Modified)
    } else {
        None
    }
}

fn map_workdir_status(st: Status) -> Option<GitFileChangeStatus> {
    if st.contains(Status::WT_NEW) {
        Some(GitFileChangeStatus::Untracked)
    } else if st.contains(Status::WT_RENAMED) {
        Some(GitFileChangeStatus::Renamed)
    } else if st.contains(Status::WT_DELETED) {
        Some(GitFileChangeStatus::Deleted)
    } else if st.contains(Status::WT_MODIFIED) || st.contains(Status::WT_TYPECHANGE) {
        Some(GitFileChangeStatus::Modified)
    } else {
        None
    }
}

pub fn repo_diff(
    repo: &Repository,
    file_path: Option<&str>,
    mode: DiffMode,
) -> Result<Vec<GitDiffEntry>, String> {
    let mut opts = DiffOptions::new();
    if let Some(path) = file_path.filter(|p| !p.is_empty()) {
        opts.pathspec(path);
    }

    let head_tree = repo.head().ok().and_then(|h| h.peel_to_tree().ok());
    let diff = match mode {
        DiffMode::HeadToWorkdirWithIndex => {
            repo.diff_tree_to_workdir_with_index(head_tree.as_ref(), Some(&mut opts))
        }
        DiffMode::IndexToWorkdir => repo.diff_index_to_workdir(None, Some(&mut opts)),
        DiffMode::HeadToIndex => repo.diff_tree_to_index(head_tree.as_ref(), None, Some(&mut opts)),
    }
    .map_err(|e| format!("failed to compute diff: {}", e))?;

    let (entries, _) = collect_diff_entries(&diff, usize::MAX, usize::MAX)?;
    Ok(entries)
}

fn truncate_utf8_to_bytes(s: &str, max_bytes: usize) -> &str {
    if s.len() <= max_bytes {
        return s;
    }
    let mut end = max_bytes;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    &s[..end]
}

fn render_bounded_patch(p: &mut Patch<'_>, max_bytes: usize) -> Result<(String, bool), String> {
    let mut patch_buf = String::new();
    let mut hit_limit = false;

    let res = p.print(&mut |_delta, _hunk, line| {
        if patch_buf.len() >= max_bytes {
            hit_limit = true;
            return false;
        }
        let origin = line.origin();
        if origin == '+' || origin == '-' || origin == ' ' {
            patch_buf.push(origin);
        }
        let avail = max_bytes.saturating_sub(patch_buf.len());
        let content = String::from_utf8_lossy(line.content());
        if content.len() > avail {
            patch_buf.push_str(truncate_utf8_to_bytes(&content, avail));
            hit_limit = true;
            return false;
        }
        patch_buf.push_str(&content);
        true
    });

    match res {
        Ok(()) => Ok((patch_buf, hit_limit)),
        Err(_) if hit_limit => Ok((patch_buf, true)),
        Err(e) if e.code() == ErrorCode::User => Ok((patch_buf, true)),
        Err(e) => Err(format!("failed to render patch: {}", e)),
    }
}

pub(crate) fn collect_diff_entries(
    diff: &Diff<'_>,
    max_files: usize,
    max_patch_bytes: usize,
) -> Result<(Vec<GitDiffEntry>, bool), String> {
    let total_deltas = diff.deltas().len();
    let cap = total_deltas.min(max_files);
    let mut entries = Vec::with_capacity(cap);
    let mut truncated = total_deltas > max_files;
    let mut total_patch_bytes = 0usize;

    for idx in 0..cap {
        let delta = diff
            .get_delta(idx)
            .ok_or_else(|| format!("missing diff delta at index {}", idx))?;
        let new_path = delta
            .new_file()
            .path()
            .map(|p| p.to_string_lossy().into_owned())
            .unwrap_or_default();
        let raw_old = delta
            .old_file()
            .path()
            .map(|p| p.to_string_lossy().into_owned());
        let old_path = match raw_old {
            Some(old) if delta.status() == Delta::Renamed || old != new_path => Some(old),
            _ => None,
        };

        let mut patch =
            Patch::from_diff(diff, idx).map_err(|e| format!("failed to build patch: {}", e))?;
        let (additions, deletions, patch_text) = if let Some(ref mut p) = patch {
            let (_, adds, dels) = p
                .line_stats()
                .map_err(|e| format!("failed to read patch stats: {}", e))?;
            if max_patch_bytes == usize::MAX {
                let buf = p
                    .to_buf()
                    .map_err(|e| format!("failed to render patch: {}", e))?;
                (
                    adds,
                    dels,
                    String::from_utf8_lossy(buf.as_ref()).into_owned(),
                )
            } else {
                let remaining = max_patch_bytes.saturating_sub(total_patch_bytes);
                if remaining == 0 {
                    truncated = true;
                    (adds, dels, String::new())
                } else {
                    let (rendered, was_truncated) = render_bounded_patch(p, remaining)?;
                    if was_truncated {
                        truncated = true;
                        total_patch_bytes = max_patch_bytes;
                    } else {
                        total_patch_bytes = total_patch_bytes.saturating_add(rendered.len());
                    }
                    (adds, dels, rendered)
                }
            }
        } else {
            (0, 0, String::new())
        };

        entries.push(GitDiffEntry {
            path: new_path,
            old_path,
            patch: patch_text,
            additions,
            deletions,
        });
    }

    Ok((entries, truncated))
}

fn clean_path_string(path: &Path) -> String {
    let raw = path.to_string_lossy();
    if raw.len() > 1 && raw.ends_with('/') {
        raw.trim_end_matches('/').to_string()
    } else {
        raw.into_owned()
    }
}

pub fn worktree_list(repo_path: &Path) -> Result<Vec<GitWorktreeInfo>, String> {
    let repo = open_repo(repo_path)?;
    let main_repo = open_main_repo(&repo)?;

    let mut result = Vec::new();

    let main_workdir = main_repo.workdir().unwrap_or_else(|| main_repo.path());
    let main_name = main_workdir
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .filter(|n| !n.is_empty())
        .unwrap_or_else(|| "main".to_string());
    let (main_branch, main_oid, main_detached) = head_info(&main_repo);

    result.push(GitWorktreeInfo {
        name: main_name,
        path: clean_path_string(main_workdir),
        branch: if main_detached {
            None
        } else {
            Some(main_branch)
        },
        head_oid: main_oid,
        is_main: true,
        is_locked: false,
    });

    let names = main_repo
        .worktrees()
        .map_err(|e| format!("failed to list worktrees: {}", e))?;

    for wt_name in names.iter().flatten().flatten() {
        let wt = match main_repo.find_worktree(wt_name) {
            Ok(wt) => wt,
            Err(_) => continue,
        };
        let is_locked = matches!(wt.is_locked(), Ok(WorktreeLockStatus::Locked(_)));
        let wt_path = clean_path_string(wt.path());

        let (branch, head_oid) = match Repository::open_from_worktree(&wt) {
            Ok(wt_repo) => {
                let (b, oid, detached) = head_info(&wt_repo);
                (if detached { None } else { Some(b) }, oid)
            }
            Err(_) => (None, None),
        };

        result.push(GitWorktreeInfo {
            name: wt.name().ok().flatten().unwrap_or(wt_name).to_string(),
            path: wt_path,
            branch,
            head_oid,
            is_main: false,
            is_locked,
        });
    }

    Ok(result)
}

pub fn worktree_add(
    repo_path: &Path,
    name: &str,
    worktree_path: &Path,
    branch: &str,
    create_branch: bool,
) -> Result<(), String> {
    if name.trim().is_empty() {
        return Err("worktree name must not be empty".to_string());
    }
    if branch.trim().is_empty() {
        return Err("branch name must not be empty".to_string());
    }
    if worktree_path.as_os_str().is_empty() {
        return Err("worktree path must not be empty".to_string());
    }

    let repo = open_repo(repo_path)?;
    let main_repo = open_main_repo(&repo)?;

    if let Some(parent) = worktree_path.parent().filter(|p| !p.as_os_str().is_empty()) {
        std::fs::create_dir_all(parent).map_err(|e| {
            format!(
                "failed to create parent directory '{}': {}",
                parent.display(),
                e
            )
        })?;
    }

    let (branch_ref, created_branch_name) = if create_branch {
        let head_commit = main_repo
            .head()
            .and_then(|h| h.peel_to_commit())
            .map_err(|e| {
                format!(
                    "cannot create branch '{}' without a HEAD commit: {}",
                    branch, e
                )
            })?;
        let created = main_repo
            .branch(branch, &head_commit, false)
            .map_err(|e| format!("failed to create branch '{}': {}", branch, e))?;
        (created.into_reference(), Some(branch.to_string()))
    } else {
        resolve_or_create_local_branch_for_worktree(&main_repo, branch)?
    };

    if let Some(local_short_name) = branch_ref
        .name()
        .ok()
        .and_then(|n| n.strip_prefix("refs/heads/"))
    {
        if let Ok(existing_wts) = worktree_list(repo_path) {
            if let Some(wt) = existing_wts
                .into_iter()
                .find(|wt| wt.branch.as_deref() == Some(local_short_name))
            {
                rollback_created_branch(&main_repo, created_branch_name.as_deref());
                return Err(format!(
                    "branch '{}' is already checked out at '{}'",
                    local_short_name, wt.path
                ));
            }
        }
    }

    let mut opts = WorktreeAddOptions::new();
    opts.reference(Some(&branch_ref));

    if let Err(e) = main_repo.worktree(name, worktree_path, Some(&opts)) {
        rollback_created_branch(&main_repo, created_branch_name.as_deref());
        return Err(format!(
            "failed to add worktree '{}' at '{}': {}",
            name,
            worktree_path.display(),
            e
        ));
    }

    Ok(())
}

fn rollback_created_branch(main_repo: &Repository, created_branch_name: Option<&str>) {
    if let Some(created) = created_branch_name {
        if let Ok(mut b) = main_repo.find_branch(created, BranchType::Local) {
            let _ = b.delete();
        }
    }
}

fn resolve_or_create_local_branch_for_worktree<'repo>(
    main_repo: &'repo Repository,
    branch: &str,
) -> Result<(git2::Reference<'repo>, Option<String>), String> {
    let (explicit_remote, remote_candidate) = if let Some(rest) = branch.strip_prefix("refs/remotes/")
    {
        (true, rest)
    } else if let Some(rest) = branch.strip_prefix("remotes/") {
        (true, rest)
    } else {
        (false, branch)
    };

    if !explicit_remote {
        if let Ok(local_branch) = main_repo.find_branch(branch, BranchType::Local) {
            return Ok((local_branch.into_reference(), None));
        }
    }

    match main_repo.find_branch(remote_candidate, BranchType::Remote) {
        Ok(remote_branch) => {
            if remote_candidate.ends_with("/HEAD") {
                return Err(format!(
                    "cannot create worktree from symbolic remote HEAD '{}'",
                    branch
                ));
            }

            let local_name = derive_local_branch_name(main_repo, remote_candidate)
                .filter(|name| !name.is_empty() && name != "HEAD")
                .ok_or_else(|| {
                    format!(
                        "could not derive local branch name from remote branch '{}'",
                        branch
                    )
                })?;

            if let Ok(existing_local) = main_repo.find_branch(&local_name, BranchType::Local) {
                return Ok((existing_local.into_reference(), None));
            }

            let commit = remote_branch
                .get()
                .peel_to_commit()
                .map_err(|e| format!("failed to peel remote branch '{}': {}", branch, e))?;
            let mut new_local = main_repo
                .branch(&local_name, &commit, false)
                .map_err(|e| format!("failed to create local branch '{}': {}", local_name, e))?;
            let _ = new_local.set_upstream(Some(remote_candidate));
            return Ok((new_local.into_reference(), Some(local_name)));
        }
        Err(remote_err) => {
            if !explicit_remote {
                if let Ok(resolved) = main_repo.resolve_reference_from_short_name(branch) {
                    return Ok((resolved, None));
                }
            }
            return Err(format!(
                "failed to resolve branch '{}': {}",
                branch, remote_err
            ));
        }
    }
}

fn derive_local_branch_name(main_repo: &Repository, remote_candidate: &str) -> Option<String> {
    if let Ok(remotes) = main_repo.remotes() {
        let mut best_remote: Option<&str> = None;
        for remote_name in remotes.iter().flatten().flatten() {
            let prefix = format!("{}/", remote_name);
            if remote_candidate.starts_with(&prefix)
                && best_remote.map_or(true, |b| remote_name.len() > b.len())
            {
                best_remote = Some(remote_name);
            }
        }
        if let Some(best) = best_remote {
            let rest = &remote_candidate[best.len() + 1..];
            return Some(rest.to_string());
        }
    }
    remote_candidate
        .split_once('/')
        .map(|(_, rest)| rest.to_string())
}

fn find_worktree_by_name_or_path(
    main_repo: &Repository,
    name_or_path: &str,
) -> Result<(String, git2::Worktree), String> {
    if let Ok(wt) = main_repo.find_worktree(name_or_path) {
        let resolved_name = wt.name().ok().flatten().unwrap_or(name_or_path).to_string();
        return Ok((resolved_name, wt));
    }

    let target_path = Path::new(name_or_path);
    let target_canon = std::fs::canonicalize(target_path).ok();
    let names = main_repo
        .worktrees()
        .map_err(|e| format!("failed to list worktrees: {}", e))?;

    for wt_name in names.iter().flatten().flatten() {
        if let Ok(wt) = main_repo.find_worktree(wt_name) {
            let wt_path = wt.path();
            if wt_path == target_path {
                return Ok((wt_name.to_string(), wt));
            }
            if let (Some(ref tc), Ok(wc)) = (&target_canon, std::fs::canonicalize(wt_path)) {
                if tc == &wc {
                    return Ok((wt_name.to_string(), wt));
                }
            }
        }
    }

    Err(format!("worktree '{}' not found", name_or_path))
}

pub fn worktree_remove(repo_path: &Path, name_or_path: &str, force: bool) -> Result<(), String> {
    if name_or_path.trim().is_empty() {
        return Err("worktree name must not be empty".to_string());
    }

    let repo = open_repo(repo_path)?;
    let main_repo = open_main_repo(&repo)?;
    let (wt_name, wt) = find_worktree_by_name_or_path(&main_repo, name_or_path)?;

    if !force && matches!(wt.is_locked(), Ok(WorktreeLockStatus::Locked(_))) {
        return Err(format!(
            "worktree '{}' is locked; pass force=true to remove",
            wt_name
        ));
    }

    if !force {
        if let Ok(wt_repo) = Repository::open_from_worktree(&wt) {
            let mut opts = StatusOptions::new();
            opts.include_untracked(true);
            if let Ok(statuses) = wt_repo.statuses(Some(&mut opts)) {
                if !statuses.is_empty() {
                    return Err(format!(
                        "worktree '{}' contains modified or untracked files; use --force to delete",
                        wt_name
                    ));
                }
            }
        }
    }

    let wt_dir: PathBuf = wt.path().to_path_buf();
    let mut prune_opts = WorktreePruneOptions::new();
    prune_opts.valid(true).working_tree(true).locked(force);
    wt.prune(Some(&mut prune_opts))
        .map_err(|e| format!("failed to remove worktree '{}': {}", wt_name, e))?;

    if wt_dir.exists() {
        std::fs::remove_dir_all(&wt_dir).map_err(|e| {
            format!(
                "worktree '{}' pruned but failed to delete '{}': {}",
                wt_name,
                wt_dir.display(),
                e
            )
        })?;
    }

    Ok(())
}

pub fn worktree_prune(repo_path: &Path) -> Result<Vec<String>, String> {
    let repo = open_repo(repo_path)?;
    let main_repo = open_main_repo(&repo)?;
    let names = main_repo
        .worktrees()
        .map_err(|e| format!("failed to list worktrees: {}", e))?;

    let mut pruned = Vec::new();
    for wt_name in names.iter().flatten().flatten() {
        let Ok(wt) = main_repo.find_worktree(wt_name) else {
            continue;
        };
        let mut opts = WorktreePruneOptions::new();
        if wt.is_prunable(Some(&mut opts)).unwrap_or(false) && wt.prune(Some(&mut opts)).is_ok() {
            pruned.push(wt_name.to_string());
        }
    }
    Ok(pruned)
}
