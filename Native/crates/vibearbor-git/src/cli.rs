use crate::models::{GitFileChangeStatus, GitRepoStatus};
use crate::ops::{self, DiffMode};
use crate::remote::{self, AuthConfig};
use git2::{
    build::RepoBuilder, BranchType, Commit, DiffOptions, ErrorCode, IndexAddOption, IndexEntry,
    IndexTime, ObjectType, Oid, Pathspec, PathspecFlags, Repository, RepositoryInitOptions,
    ResetType, Signature, StashFlags, StatusOptions, TreeWalkMode, TreeWalkResult,
};
use std::collections::{BTreeSet, HashMap};
use std::path::{Component, Path, PathBuf};

#[derive(Debug, Clone)]
pub struct CliOutput {
    pub exit_code: i32,
    pub stdout: String,
    pub stderr: String,
}

impl CliOutput {
    pub fn ok(stdout: impl Into<String>) -> Self {
        Self {
            exit_code: 0,
            stdout: stdout.into(),
            stderr: String::new(),
        }
    }

    pub fn err(code: i32, stderr: impl Into<String>) -> Self {
        Self {
            exit_code: code,
            stdout: String::new(),
            stderr: stderr.into(),
        }
    }
}

pub fn version_string() -> String {
    let ver = git2::Version::get();
    let (major, minor, rev) = ver.libgit2_version();
    format!(
        "vibearbor-git {} (libgit2 {}.{}.{}, https={}, ssh={})",
        env!("CARGO_PKG_VERSION"),
        major,
        minor,
        rev,
        if ver.https() { "yes" } else { "no" },
        if ver.ssh() { "yes" } else { "no" }
    )
}

pub fn execute_cli(args: &[String], cwd: &Path, auth: &AuthConfig) -> CliOutput {
    let mut idx = 0;
    if let Some(first) = args.first() {
        let name = Path::new(first)
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or(first.as_str());
        if name == "git" {
            idx = 1;
        }
    }

    let mut effective_cwd = cwd.to_path_buf();
    let mut config_overrides: HashMap<String, String> = HashMap::new();
    while idx < args.len() {
        match args[idx].as_str() {
            "-C" => {
                if idx + 1 >= args.len() {
                    return CliOutput::err(129, "error: option `-C' requires a value\n");
                }
                effective_cwd = resolve_path(&effective_cwd, &args[idx + 1]);
                idx += 2;
            }
            "-c" => {
                if idx + 1 >= args.len() {
                    return CliOutput::err(129, "error: option `-c' requires a value\n");
                }
                if let Err(msg) = parse_config_override(&args[idx + 1], &mut config_overrides) {
                    return CliOutput::err(129, msg);
                }
                idx += 2;
            }
            s if s.starts_with("-c") && s.len() > 2 => {
                let raw = s.strip_prefix("-c").unwrap_or("");
                if let Err(msg) = parse_config_override(raw, &mut config_overrides) {
                    return CliOutput::err(129, msg);
                }
                idx += 1;
            }
            "--version" | "-v" => {
                return CliOutput::ok(format!("{}\n", version_string()));
            }
            _ => break,
        }
    }

    if idx >= args.len() {
        return CliOutput::err(1, "usage: git <command> [<args>]\n");
    }

    let cmd = args[idx].as_str();
    let rest = &args[idx + 1..];

    let res = match cmd {
        "init" => cmd_init(&effective_cwd, rest, &config_overrides),
        "clone" => cmd_clone(&effective_cwd, rest, auth),
        "status" => cmd_status(&effective_cwd, rest),
        "diff" => cmd_diff(&effective_cwd, rest),
        "add" => cmd_add(&effective_cwd, rest),
        "rm" => cmd_rm(&effective_cwd, rest),
        "commit" => cmd_commit(&effective_cwd, rest, &config_overrides),
        "log" => cmd_log(&effective_cwd, rest),
        "branch" => cmd_branch(&effective_cwd, rest),
        "checkout" => cmd_checkout(&effective_cwd, rest),
        "switch" => cmd_switch(&effective_cwd, rest),
        "restore" => cmd_restore(&effective_cwd, rest),
        "worktree" => cmd_worktree(&effective_cwd, rest),
        "remote" => cmd_remote(&effective_cwd, rest),
        "fetch" => cmd_fetch(&effective_cwd, rest, auth),
        "pull" => cmd_pull(&effective_cwd, rest, auth, &config_overrides),
        "push" => cmd_push(&effective_cwd, rest, auth),
        "rev-parse" => cmd_rev_parse(&effective_cwd, rest),
        "tag" => cmd_tag(&effective_cwd, rest),
        "reset" => cmd_reset(&effective_cwd, rest),
        "stash" => cmd_stash(&effective_cwd, rest, &config_overrides),
        "--help" | "-h" | "help" => Ok(format!("{}\n", version_string())),
        other => Err(format!("git: '{}' is not a git command.\n", other)),
    };

    match res {
        Ok(stdout) => CliOutput::ok(stdout),
        Err(msg) => {
            let formatted = if msg.ends_with('\n') {
                msg
            } else {
                format!("{}\n", msg)
            };
            CliOutput::err(1, formatted)
        }
    }
}

fn resolve_path(cwd: &Path, raw: &str) -> PathBuf {
    let p = Path::new(raw);
    if p.is_absolute() {
        p.to_path_buf()
    } else {
        cwd.join(p)
    }
}

fn make_relative_to_workdir(repo: &Repository, cwd: &Path, raw: &str) -> Result<PathBuf, String> {
    let workdir = repo
        .workdir()
        .ok_or_else(|| "operation not supported in bare repository".to_string())?;
    let abs_input = resolve_path(cwd, raw);
    if let Ok(rel) = abs_input.strip_prefix(workdir) {
        return Ok(rel.to_path_buf());
    }
    if let (Ok(canon_wd), Ok(canon_in)) = (
        std::fs::canonicalize(workdir),
        std::fs::canonicalize(&abs_input),
    ) {
        if let Ok(rel) = canon_in.strip_prefix(&canon_wd) {
            return Ok(rel.to_path_buf());
        }
    }
    Ok(PathBuf::from(raw))
}

fn parse_config_override(raw: &str, overrides: &mut HashMap<String, String>) -> Result<(), String> {
    let (key, val) = match raw.split_once('=') {
        Some((k, v)) => (k.trim(), v.to_string()),
        None => (raw.trim(), "true".to_string()),
    };
    if key.is_empty() {
        return Err("error: invalid config override `-c' with empty key\n".to_string());
    }
    overrides.insert(key.to_ascii_lowercase(), val);
    Ok(())
}

fn default_signature(
    repo: &Repository,
    config_overrides: &HashMap<String, String>,
) -> Result<Signature<'static>, String> {
    let cfg = repo.config().ok();
    let cfg_name = cfg
        .as_ref()
        .and_then(|c| c.get_string("user.name").ok())
        .filter(|s| !s.trim().is_empty());
    let cfg_email = cfg
        .as_ref()
        .and_then(|c| c.get_string("user.email").ok())
        .filter(|s| !s.trim().is_empty());

    let name = config_overrides
        .get("user.name")
        .filter(|s| !s.trim().is_empty())
        .cloned()
        .or(cfg_name)
        .unwrap_or_else(|| "VibeArbor User".to_string());
    let email = config_overrides
        .get("user.email")
        .filter(|s| !s.trim().is_empty())
        .cloned()
        .or(cfg_email)
        .unwrap_or_else(|| "user@vibearbor.local".to_string());

    Signature::now(&name, &email).map_err(|e| format!("failed to create signature: {}", e))
}

fn ensure_safe_repo_origin_url(
    repo: &Repository,
    remote_name: &str,
    auth: &AuthConfig,
) -> Result<String, String> {
    let remote = repo.find_remote(remote_name).map_err(|e| {
        format!(
            "fatal: '{}' does not appear to be a git repository ({})",
            remote_name, e
        )
    })?;
    let url = remote
        .url()
        .map_err(|_| format!("remote '{}' has no valid UTF-8 URL", remote_name))?
        .to_string();
    remote::ensure_transport_supported(&url, auth)?;
    Ok(url)
}

fn cmd_init(
    cwd: &Path,
    args: &[String],
    config_overrides: &HashMap<String, String>,
) -> Result<String, String> {
    let mut bare = false;
    let mut initial_branch: Option<String> = config_overrides
        .get("init.defaultbranch")
        .filter(|s| !s.trim().is_empty())
        .cloned();
    let mut target: Option<String> = None;

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--bare" => bare = true,
            "-b" | "--initial-branch" => {
                i += 1;
                let branch = args
                    .get(i)
                    .ok_or_else(|| "option `-b' requires a branch name".to_string())?;
                initial_branch = Some(branch.clone());
            }
            s if s.starts_with("--initial-branch=") => {
                initial_branch = s.strip_prefix("--initial-branch=").map(ToOwned::to_owned);
            }
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            path_arg => target = Some(path_arg.to_string()),
        }
        i += 1;
    }

    let path = target
        .as_deref()
        .map(|p| resolve_path(cwd, p))
        .unwrap_or_else(|| cwd.to_path_buf());

    let mut opts = RepositoryInitOptions::new();
    opts.bare(bare).mkpath(true);
    if let Some(ref b) = initial_branch {
        opts.initial_head(b);
    }

    let repo = Repository::init_opts(&path, &opts).map_err(|e| {
        format!(
            "failed to initialize repository at '{}': {}",
            path.display(),
            e
        )
    })?;
    Ok(format!(
        "Initialized empty Git repository in {}\n",
        repo.path().display()
    ))
}

fn cmd_clone(cwd: &Path, args: &[String], auth: &AuthConfig) -> Result<String, String> {
    let mut branch: Option<String> = None;
    let mut positional: Vec<String> = Vec::new();

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "-b" | "--branch" => {
                i += 1;
                let b = args
                    .get(i)
                    .ok_or_else(|| "option `-b' requires a branch name".to_string())?;
                branch = Some(b.clone());
            }
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            arg => positional.push(arg.to_string()),
        }
        i += 1;
    }

    let url = positional
        .first()
        .ok_or_else(|| "usage: git clone <repository> [<directory>]".to_string())?;
    remote::ensure_transport_supported(url, auth)?;

    let dest = if let Some(dir) = positional.get(1) {
        resolve_path(cwd, dir)
    } else {
        let base = url
            .trim_end_matches('/')
            .rsplit('/')
            .next()
            .unwrap_or("repo");
        let base = base.strip_suffix(".git").unwrap_or(base);
        let name = if base.is_empty() { "repo" } else { base };
        cwd.join(name)
    };

    let mut builder = RepoBuilder::new();
    builder.fetch_options(remote::make_fetch_options(auth));
    if let Some(ref b) = branch {
        builder.branch(b);
    }

    builder
        .clone(url, &dest)
        .map_err(|e| format!("fatal: clone of '{}' failed: {}", url, e))?;

    Ok(format!("Cloning into '{}'...\ndone.\n", dest.display()))
}

fn cmd_status(cwd: &Path, args: &[String]) -> Result<String, String> {
    let mut porcelain = false;
    for arg in args {
        match arg.as_str() {
            "--porcelain" | "-s" | "--short" => porcelain = true,
            _ => {}
        }
    }

    let repo = ops::open_repo(cwd)?;
    let status = ops::repo_status(&repo)?;
    Ok(format_status(&status, porcelain))
}

fn format_status(status: &GitRepoStatus, porcelain: bool) -> String {
    if porcelain {
        use std::collections::BTreeMap;
        let mut by_path: BTreeMap<&str, (char, char)> = BTreeMap::new();
        for ch in &status.changes {
            let entry = by_path.entry(ch.path.as_str()).or_insert((' ', ' '));
            match (ch.staged, ch.status) {
                (_, GitFileChangeStatus::Untracked) => {
                    *entry = ('?', '?');
                }
                (_, GitFileChangeStatus::Conflicted) => {
                    *entry = ('U', 'U');
                }
                (true, GitFileChangeStatus::Added) => entry.0 = 'A',
                (true, GitFileChangeStatus::Modified) => entry.0 = 'M',
                (true, GitFileChangeStatus::Deleted) => entry.0 = 'D',
                (true, GitFileChangeStatus::Renamed) => entry.0 = 'R',
                (false, GitFileChangeStatus::Added) => entry.1 = 'A',
                (false, GitFileChangeStatus::Modified) => entry.1 = 'M',
                (false, GitFileChangeStatus::Deleted) => entry.1 = 'D',
                (false, GitFileChangeStatus::Renamed) => entry.1 = 'R',
            }
        }
        let mut out = String::new();
        for (path, (x, y)) in by_path {
            out.push(x);
            out.push(y);
            out.push(' ');
            out.push_str(path);
            out.push('\n');
        }
        return out;
    }

    let mut out = if status.is_detached {
        format!(
            "HEAD detached at {}\n",
            status
                .head_oid
                .as_deref()
                .map(|s| &s[..s.len().min(7)])
                .unwrap_or("unknown")
        )
    } else {
        format!("On branch {}\n", status.branch)
    };

    if status.changes.is_empty() {
        out.push_str("nothing to commit, working tree clean\n");
        return out;
    }

    let staged: Vec<_> = status.changes.iter().filter(|c| c.staged).collect();
    let unstaged: Vec<_> = status
        .changes
        .iter()
        .filter(|c| !c.staged && c.status != GitFileChangeStatus::Untracked)
        .collect();
    let untracked: Vec<_> = status
        .changes
        .iter()
        .filter(|c| c.status == GitFileChangeStatus::Untracked)
        .collect();

    if !staged.is_empty() {
        out.push_str("Changes to be committed:\n");
        for c in staged {
            out.push_str(&format!("\t{:?}:   {}\n", c.status, c.path));
        }
    }
    if !unstaged.is_empty() {
        out.push_str("Changes not staged for commit:\n");
        for c in unstaged {
            out.push_str(&format!("\t{:?}:   {}\n", c.status, c.path));
        }
    }
    if !untracked.is_empty() {
        out.push_str("Untracked files:\n");
        for c in untracked {
            out.push_str(&format!("\t{}\n", c.path));
        }
    }

    out
}

fn cmd_diff(cwd: &Path, args: &[String]) -> Result<String, String> {
    let mut cached = false;
    let mut stat_only = false;
    let mut paths: Vec<String> = Vec::new();

    for arg in args {
        match arg.as_str() {
            "--cached" | "--staged" => cached = true,
            "--stat" => stat_only = true,
            "--" => {}
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            p => paths.push(p.to_string()),
        }
    }

    let repo = ops::open_repo(cwd)?;
    let mode = if cached {
        DiffMode::HeadToIndex
    } else {
        DiffMode::IndexToWorkdir
    };

    if stat_only {
        let mut opts = DiffOptions::new();
        for p in &paths {
            opts.pathspec(p);
        }
        let head_tree = repo.head().ok().and_then(|h| h.peel_to_tree().ok());
        let diff = match mode {
            DiffMode::HeadToIndex => {
                repo.diff_tree_to_index(head_tree.as_ref(), None, Some(&mut opts))
            }
            DiffMode::IndexToWorkdir => repo.diff_index_to_workdir(None, Some(&mut opts)),
            DiffMode::HeadToWorkdirWithIndex => {
                repo.diff_tree_to_workdir_with_index(head_tree.as_ref(), Some(&mut opts))
            }
        }
        .map_err(|e| format!("failed to compute diff: {}", e))?;

        let stats = diff
            .stats()
            .map_err(|e| format!("failed to compute diff stats: {}", e))?;
        let buf = stats
            .to_buf(git2::DiffStatsFormat::FULL, 80)
            .map_err(|e| format!("failed to format diff stats: {}", e))?;
        return Ok(String::from_utf8_lossy(buf.as_ref()).into_owned());
    }

    let mut out = String::new();
    if paths.is_empty() {
        for entry in ops::repo_diff(&repo, None, mode)? {
            out.push_str(&entry.patch);
        }
    } else {
        for p in &paths {
            for entry in ops::repo_diff(&repo, Some(p), mode)? {
                out.push_str(&entry.patch);
            }
        }
    }
    Ok(out)
}

fn cmd_add(cwd: &Path, args: &[String]) -> Result<String, String> {
    if args.is_empty() {
        return Err("Nothing specified, nothing added.".to_string());
    }
    let repo = ops::open_repo(cwd)?;
    let mut index = repo
        .index()
        .map_err(|e| format!("failed to open index: {}", e))?;

    let mut add_all = false;
    let mut paths: Vec<String> = Vec::new();
    for arg in args {
        match arg.as_str() {
            "-A" | "--all" => add_all = true,
            "." => add_all = true,
            "--" => {}
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            p => paths.push(p.to_string()),
        }
    }

    if add_all {
        index
            .add_all(["*"].iter(), IndexAddOption::DEFAULT, None)
            .map_err(|e| format!("failed to stage files: {}", e))?;
        index
            .update_all(["*"].iter(), None)
            .map_err(|e| format!("failed to update index: {}", e))?;
    } else {
        for raw in paths {
            let abs = resolve_path(cwd, &raw);
            let rel = make_relative_to_workdir(&repo, cwd, &raw)?;
            if abs.is_dir() {
                let pattern = rel.to_string_lossy().into_owned();
                let spec = if pattern.is_empty() { "*" } else { &pattern };
                index
                    .add_all([spec].iter(), IndexAddOption::DEFAULT, None)
                    .map_err(|e| format!("failed to add '{}': {}", raw, e))?;
                index
                    .update_all([spec].iter(), None)
                    .map_err(|e| format!("failed to update '{}': {}", raw, e))?;
            } else if abs.exists() {
                index
                    .add_path(&rel)
                    .map_err(|e| format!("failed to add '{}': {}", raw, e))?;
            } else {
                index
                    .remove_path(&rel)
                    .map_err(|e| format!("pathspec '{}' did not match any files: {}", raw, e))?;
            }
        }
    }

    index
        .write()
        .map_err(|e| format!("failed to write index: {}", e))?;
    Ok(String::new())
}

fn cmd_rm(cwd: &Path, args: &[String]) -> Result<String, String> {
    let mut cached = false;
    let mut recursive = false;
    let mut force = false;
    let mut paths: Vec<String> = Vec::new();

    for arg in args {
        match arg.as_str() {
            "--cached" => cached = true,
            "-r" => recursive = true,
            "-f" | "--force" => force = true,
            "--" => {}
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            p => paths.push(p.to_string()),
        }
    }
    let _ = (recursive, force);

    if paths.is_empty() {
        return Err("usage: git rm [--cached] <file>...".to_string());
    }

    let repo = ops::open_repo(cwd)?;
    let mut index = repo
        .index()
        .map_err(|e| format!("failed to open index: {}", e))?;

    let mut out = String::new();
    for raw in paths {
        let rel = make_relative_to_workdir(&repo, cwd, &raw)?;
        let abs = resolve_path(cwd, &raw);
        if abs.is_dir() {
            let prefix = rel.to_string_lossy().into_owned();
            index
                .remove_all([prefix.as_str()].iter(), None)
                .map_err(|e| format!("failed to remove '{}': {}", raw, e))?;
            if !cached && abs.exists() {
                std::fs::remove_dir_all(&abs)
                    .map_err(|e| format!("failed to remove directory '{}': {}", raw, e))?;
            }
        } else {
            index
                .remove_path(&rel)
                .map_err(|e| format!("pathspec '{}' did not match any files: {}", raw, e))?;
            if !cached && abs.exists() {
                std::fs::remove_file(&abs)
                    .map_err(|e| format!("failed to remove file '{}': {}", raw, e))?;
            }
        }
        out.push_str(&format!("rm '{}'\n", rel.display()));
    }

    index
        .write()
        .map_err(|e| format!("failed to write index: {}", e))?;
    Ok(out)
}

fn cmd_commit(
    cwd: &Path,
    args: &[String],
    config_overrides: &HashMap<String, String>,
) -> Result<String, String> {
    let mut message: Option<String> = None;
    let mut amend = false;
    let mut allow_empty = false;

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "-m" | "--message" => {
                i += 1;
                let msg = args
                    .get(i)
                    .ok_or_else(|| "option `-m' requires a commit message".to_string())?;
                message = Some(msg.clone());
            }
            "--amend" => amend = true,
            "--allow-empty" => allow_empty = true,
            "--no-edit" => {}
            s if s.starts_with("-m") => {
                message = s.strip_prefix("-m").map(ToOwned::to_owned);
            }
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            _ => {}
        }
        i += 1;
    }

    let repo = ops::open_repo(cwd)?;
    let sig = default_signature(&repo, config_overrides)?;

    let mut index = repo
        .index()
        .map_err(|e| format!("failed to open index: {}", e))?;
    let tree_oid = index
        .write_tree()
        .map_err(|e| format!("failed to write tree: {}", e))?;
    let tree = repo
        .find_tree(tree_oid)
        .map_err(|e| format!("failed to find tree: {}", e))?;

    if amend {
        let head_commit = repo
            .head()
            .and_then(|h| h.peel_to_commit())
            .map_err(|e| format!("cannot amend without HEAD commit: {}", e))?;
        let msg = message
            .as_deref()
            .or_else(|| head_commit.message().ok())
            .unwrap_or("Amended commit");
        let oid = head_commit
            .amend(
                Some("HEAD"),
                Some(&sig),
                Some(&sig),
                None,
                Some(msg),
                Some(&tree),
            )
            .map_err(|e| format!("failed to amend commit: {}", e))?;
        let first_line = msg.lines().next().unwrap_or("");
        return Ok(format!(
            "[{} {}] {}\n",
            ops::head_info(&repo).0,
            &oid.to_string()[..7],
            first_line
        ));
    }

    let msg = message
        .ok_or_else(|| "Aborting commit due to empty commit message (-m required).".to_string())?;

    let mut parents: Vec<Commit> = Vec::new();
    match repo.head() {
        Ok(head) => {
            let parent = head
                .peel_to_commit()
                .map_err(|e| format!("failed to resolve HEAD commit: {}", e))?;
            if !allow_empty && parent.tree_id() == tree.id() {
                return Err("nothing to commit, working tree clean".to_string());
            }
            parents.push(parent);
        }
        Err(e) if e.code() == ErrorCode::UnbornBranch => {
            if !allow_empty && index.is_empty() {
                return Err("nothing to commit".to_string());
            }
        }
        Err(e) => return Err(format!("failed to read HEAD: {}", e)),
    }

    let parent_refs: Vec<&Commit> = parents.iter().collect();
    let oid = repo
        .commit(Some("HEAD"), &sig, &sig, &msg, &tree, &parent_refs)
        .map_err(|e| format!("failed to create commit: {}", e))?;

    let branch = ops::head_info(&repo).0;
    let first_line = msg.lines().next().unwrap_or("");
    Ok(format!(
        "[{} {}] {}\n",
        branch,
        &oid.to_string()[..7],
        first_line
    ))
}

fn cmd_log(cwd: &Path, args: &[String]) -> Result<String, String> {
    let mut limit: Option<usize> = None;
    let mut oneline = false;

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "-n" | "--max-count" => {
                i += 1;
                let val = args
                    .get(i)
                    .ok_or_else(|| "option `-n' requires a numeric count".to_string())?;
                limit = Some(
                    val.parse::<usize>()
                        .map_err(|_| format!("invalid log count '{}'", val))?,
                );
            }
            "--oneline" => oneline = true,
            s if s.starts_with("-n") => {
                let val = s.strip_prefix("-n").unwrap_or("");
                limit = Some(
                    val.parse::<usize>()
                        .map_err(|_| format!("invalid log count '{}'", val))?,
                );
            }
            s if s.starts_with('-') && s[1..].chars().all(|c| c.is_ascii_digit()) => {
                limit = Some(
                    s[1..]
                        .parse::<usize>()
                        .map_err(|_| format!("invalid log count '{}'", s))?,
                );
            }
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            _ => {}
        }
        i += 1;
    }

    let repo = ops::open_repo(cwd)?;
    let mut revwalk = repo
        .revwalk()
        .map_err(|e| format!("failed to create revwalk: {}", e))?;
    if revwalk.push_head().is_err() {
        return Err("your current branch does not have any commits yet".to_string());
    }
    revwalk
        .set_sorting(git2::Sort::TIME | git2::Sort::TOPOLOGICAL)
        .map_err(|e| format!("failed to set log sorting: {}", e))?;

    let mut out = String::new();
    for (idx, oid_res) in revwalk.enumerate() {
        if let Some(max) = limit {
            if idx >= max {
                break;
            }
        }
        let oid = oid_res.map_err(|e| format!("revwalk error: {}", e))?;
        let commit = repo
            .find_commit(oid)
            .map_err(|e| format!("failed to load commit {}: {}", oid, e))?;
        let msg = commit.message().ok().unwrap_or("");
        let summary = commit.summary().ok().flatten().unwrap_or("");

        if oneline {
            out.push_str(&format!("{} {}\n", &oid.to_string()[..7], summary));
        } else {
            let author = commit.author();
            out.push_str(&format!(
                "commit {}\nAuthor: {} <{}>\n\n    {}\n\n",
                oid,
                author.name().unwrap_or(""),
                author.email().unwrap_or(""),
                msg.trim_end().replace('\n', "\n    ")
            ));
        }
    }

    Ok(out)
}

fn cmd_branch(cwd: &Path, args: &[String]) -> Result<String, String> {
    let mut show_all = false;
    let mut show_remote = false;
    let mut delete = false;
    let mut force_delete = false;
    let mut rename = false;
    let mut positional: Vec<String> = Vec::new();

    for arg in args {
        match arg.as_str() {
            "-a" | "--all" => show_all = true,
            "-r" | "--remotes" => show_remote = true,
            "-d" | "--delete" => delete = true,
            "-D" => {
                delete = true;
                force_delete = true;
            }
            "-m" | "-M" | "--move" => rename = true,
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            name => positional.push(name.to_string()),
        }
    }

    let repo = ops::open_repo(cwd)?;

    if delete {
        let name = positional
            .first()
            .ok_or_else(|| "branch name required".to_string())?;
        let mut branch = repo
            .find_branch(name, BranchType::Local)
            .map_err(|e| format!("branch '{}' not found: {}", name, e))?;
        if branch.is_head() && !force_delete {
            return Err(format!(
                "Cannot delete branch '{}' checked out at worktree",
                name
            ));
        }
        branch
            .delete()
            .map_err(|e| format!("failed to delete branch '{}': {}", name, e))?;
        return Ok(format!("Deleted branch {}.\n", name));
    }

    if rename {
        let (old_name, new_name) = match positional.len() {
            1 => (ops::head_info(&repo).0, positional[0].clone()),
            2 => (positional[0].clone(), positional[1].clone()),
            _ => return Err("usage: git branch -m [<oldbranch>] <newbranch>".to_string()),
        };
        let mut branch = repo
            .find_branch(&old_name, BranchType::Local)
            .map_err(|e| format!("branch '{}' not found: {}", old_name, e))?;
        branch.rename(&new_name, false).map_err(|e| {
            format!(
                "failed to rename branch '{}' to '{}': {}",
                old_name, new_name, e
            )
        })?;
        return Ok(String::new());
    }

    if let Some(new_name) = positional.first() {
        let commit = repo
            .head()
            .and_then(|h| h.peel_to_commit())
            .map_err(|e| format!("cannot create branch without HEAD commit: {}", e))?;
        repo.branch(new_name, &commit, false)
            .map_err(|e| format!("failed to create branch '{}': {}", new_name, e))?;
        return Ok(String::new());
    }

    let filter = if show_all {
        None
    } else if show_remote {
        Some(BranchType::Remote)
    } else {
        Some(BranchType::Local)
    };

    let branches = repo
        .branches(filter)
        .map_err(|e| format!("failed to list branches: {}", e))?;
    let mut out = String::new();
    for item in branches {
        let (branch, btype) = item.map_err(|e| format!("branch iteration error: {}", e))?;
        let name = branch
            .name()
            .map_err(|e| format!("invalid branch name: {}", e))?
            .unwrap_or("");
        let prefix = if branch.is_head() { "* " } else { "  " };
        if btype == BranchType::Remote {
            out.push_str(&format!("{}remotes/{}\n", prefix, name));
        } else {
            out.push_str(&format!("{}{}\n", prefix, name));
        }
    }
    Ok(out)
}

fn clean_lexical_path(path: &Path) -> PathBuf {
    let mut out: Vec<Component<'_>> = Vec::new();
    for comp in path.components() {
        match comp {
            Component::CurDir => {}
            Component::ParentDir => match out.last() {
                Some(Component::Normal(_)) => {
                    out.pop();
                }
                Some(Component::RootDir) | Some(Component::Prefix(_)) => {}
                _ => out.push(Component::ParentDir),
            },
            other => out.push(other),
        }
    }
    let mut pb = PathBuf::new();
    for comp in out {
        pb.push(comp.as_os_str());
    }
    pb
}

fn canonicalize_longest_existing_prefix(path: &Path) -> PathBuf {
    let cleaned = clean_lexical_path(path);
    let mut cur = cleaned.as_path();
    let mut tail: Vec<std::ffi::OsString> = Vec::new();
    loop {
        if let Ok(canon) = std::fs::canonicalize(cur) {
            let mut out = canon;
            for part in tail.into_iter().rev() {
                out.push(part);
            }
            return clean_lexical_path(&out);
        }
        match (cur.parent(), cur.file_name()) {
            (Some(parent), Some(name)) => {
                tail.push(name.to_os_string());
                cur = parent;
            }
            _ => return cleaned,
        }
    }
}

fn canonicalize_preserving_final_symlink(path: &Path) -> PathBuf {
    let cleaned = clean_lexical_path(path);
    let is_symlink = std::fs::symlink_metadata(&cleaned)
        .map(|m| m.file_type().is_symlink())
        .unwrap_or(false);
    if is_symlink {
        if let (Some(parent), Some(name)) = (cleaned.parent(), cleaned.file_name()) {
            let canon_parent = canonicalize_longest_existing_prefix(parent);
            return clean_lexical_path(&canon_parent.join(name));
        }
    }
    canonicalize_longest_existing_prefix(&cleaned)
}

fn normalize_repo_pathspec(repo: &Repository, cwd: &Path, raw: &str) -> Result<String, String> {
    let workdir = repo
        .workdir()
        .ok_or_else(|| "operation not supported in bare repository".to_string())?;
    let canon_workdir = canonicalize_longest_existing_prefix(workdir);
    let canon_cwd = canonicalize_longest_existing_prefix(cwd);

    let raw_path = Path::new(raw);
    let candidate = if raw_path.is_absolute() {
        canonicalize_preserving_final_symlink(raw_path)
    } else {
        canonicalize_preserving_final_symlink(&canon_cwd.join(raw_path))
    };

    let rel = candidate
        .strip_prefix(&canon_workdir)
        .map_err(|_| format!("'{}' is outside repository", raw))?;

    let parts: Vec<String> = rel
        .components()
        .filter_map(|c| match c {
            Component::Normal(s) => Some(s.to_string_lossy().into_owned()),
            _ => None,
        })
        .collect();
    Ok(parts.join("/"))
}

fn collect_index_paths(repo: &Repository) -> Result<Vec<String>, String> {
    let index = repo
        .index()
        .map_err(|e| format!("failed to open index: {}", e))?;
    let mut paths = BTreeSet::new();
    for entry in index.iter() {
        let path = String::from_utf8_lossy(&entry.path).into_owned();
        if !path.is_empty() {
            paths.insert(path);
        }
    }
    Ok(paths.into_iter().collect())
}

fn collect_tree_paths(tree: &git2::Tree<'_>) -> Result<Vec<String>, String> {
    let mut paths = BTreeSet::new();
    tree.walk(TreeWalkMode::PreOrder, |root, entry| {
        if entry.kind() != Some(ObjectType::Tree) {
            if let Ok(name) = entry.name() {
                let full = if root.is_empty() {
                    name.to_string()
                } else {
                    format!("{}{}", root, name)
                };
                paths.insert(full);
            }
        }
        TreeWalkResult::Ok
    })
    .map_err(|e| format!("failed to walk tree: {}", e))?;
    Ok(paths.into_iter().collect())
}

fn collect_tree_and_index_paths(
    repo: &Repository,
    source_tree: Option<&git2::Tree<'_>>,
) -> Result<Vec<String>, String> {
    let mut candidates = BTreeSet::new();
    if let Some(tree) = source_tree {
        for p in collect_tree_paths(tree)? {
            candidates.insert(p);
        }
    }
    for p in collect_index_paths(repo)? {
        candidates.insert(p);
    }
    Ok(candidates.into_iter().collect())
}

fn match_pathspecs(
    candidates: &[String],
    specs: &[(String, String)],
) -> Result<Vec<String>, String> {
    let mut matched = BTreeSet::new();

    for (raw, spec) in specs {
        if spec.is_empty() {
            for p in candidates {
                matched.insert(p.clone());
            }
            continue;
        }

        let dir_prefix = format!("{}/", spec);
        let mut local_matches: Vec<&String> = candidates
            .iter()
            .filter(|p| *p == spec || p.starts_with(&dir_prefix))
            .collect();

        if local_matches.is_empty()
            && (spec.contains('*') || spec.contains('?') || spec.contains('['))
        {
            let ps = Pathspec::new([spec.as_str()])
                .map_err(|e| format!("invalid pathspec '{}': {}", raw, e))?;
            local_matches = candidates
                .iter()
                .filter(|p| ps.matches_path(Path::new(p), PathspecFlags::DEFAULT))
                .collect();
        }

        if local_matches.is_empty() {
            return Err(format!(
                "error: pathspec '{}' did not match any file(s) known to git",
                raw
            ));
        }

        for p in local_matches {
            matched.insert(p.clone());
        }
    }

    Ok(matched.into_iter().collect())
}

fn update_index_paths_from_tree(
    repo: &Repository,
    source_tree: Option<&git2::Tree<'_>>,
    paths: &[String],
) -> Result<(), String> {
    let mut index = repo
        .index()
        .map_err(|e| format!("failed to open index: {}", e))?;

    for rel in paths {
        let rel_path = Path::new(rel);
        let _ = index.conflict_remove(rel_path);

        let tree_entry = source_tree
            .and_then(|tree| tree.get_path(rel_path).ok())
            .filter(|entry| entry.kind() != Some(ObjectType::Tree));

        if let Some(entry) = tree_entry {
            let file_size = repo
                .find_blob(entry.id())
                .map(|b| b.size() as u32)
                .unwrap_or(0);
            let idx_entry = IndexEntry {
                ctime: IndexTime::new(0, 0),
                mtime: IndexTime::new(0, 0),
                dev: 0,
                ino: 0,
                mode: entry.filemode() as u32,
                uid: 0,
                gid: 0,
                file_size,
                id: entry.id(),
                flags: 0,
                flags_extended: 0,
                path: rel.as_bytes().to_vec(),
            };
            index
                .add(&idx_entry)
                .map_err(|e| format!("failed to update index for '{}': {}", rel, e))?;
        } else {
            let _ = index.remove_path(rel_path);
        }
    }

    index
        .write()
        .map_err(|e| format!("failed to write index: {}", e))?;
    Ok(())
}

fn checkout_exact_paths_from_index(repo: &Repository, paths: &[String]) -> Result<(), String> {
    if paths.is_empty() {
        return Ok(());
    }
    let mut cb = git2::build::CheckoutBuilder::new();
    cb.force().disable_pathspec_match(true);
    for p in paths {
        cb.path(p);
    }
    repo.checkout_index(None, Some(&mut cb))
        .map_err(|e| format!("failed to checkout paths from index: {}", e))
}

fn checkout_exact_paths_from_tree(
    repo: &Repository,
    tree: &git2::Tree<'_>,
    paths: &[String],
) -> Result<(), String> {
    if paths.is_empty() {
        return Ok(());
    }
    let mut cb = git2::build::CheckoutBuilder::new();
    cb.force().disable_pathspec_match(true).update_index(false);
    for p in paths {
        cb.path(p);
    }
    repo.checkout_tree(tree.as_object(), Some(&mut cb))
        .map_err(|e| format!("failed to checkout paths from tree: {}", e))
}

fn normalize_pathspecs(
    repo: &Repository,
    cwd: &Path,
    raw_paths: &[String],
) -> Result<Vec<(String, String)>, String> {
    raw_paths
        .iter()
        .map(|raw| {
            let norm = normalize_repo_pathspec(repo, cwd, raw)?;
            Ok((raw.clone(), norm))
        })
        .collect()
}

fn checkout_paths_from_index(
    repo: &Repository,
    cwd: &Path,
    raw_paths: &[String],
    quiet: bool,
) -> Result<String, String> {
    let specs = normalize_pathspecs(repo, cwd, raw_paths)?;
    let candidates = collect_index_paths(repo)?;
    let matched = match_pathspecs(&candidates, &specs)?;
    checkout_exact_paths_from_index(repo, &matched)?;
    if quiet {
        Ok(String::new())
    } else {
        Ok(format!(
            "Updated {} path(s) from the index\n",
            matched.len()
        ))
    }
}

fn checkout_paths_from_tree_spec(
    repo: &Repository,
    cwd: &Path,
    tree_spec: &str,
    raw_paths: &[String],
    quiet: bool,
) -> Result<String, String> {
    let obj = repo
        .revparse_single(tree_spec)
        .map_err(|e| format!("fatal: invalid reference: {} ({})", tree_spec, e))?;
    let tree = obj
        .peel_to_tree()
        .map_err(|e| format!("fatal: '{}' is not a tree-ish: {}", tree_spec, e))?;
    let oid_str = obj.id().to_string();
    let short_oid = &oid_str[..oid_str.len().min(7)];
    let specs = normalize_pathspecs(repo, cwd, raw_paths)?;
    let candidates = collect_tree_paths(&tree)?;
    let matched = match_pathspecs(&candidates, &specs)?;
    update_index_paths_from_tree(repo, Some(&tree), &matched)?;
    checkout_exact_paths_from_tree(repo, &tree, &matched)?;
    if quiet {
        Ok(String::new())
    } else {
        Ok(format!(
            "Updated {} path(s) from {}\n",
            matched.len(),
            short_oid
        ))
    }
}

fn cmd_checkout(cwd: &Path, args: &[String]) -> Result<String, String> {
    let mut create_branch = false;
    let mut force_create = false;
    let mut force = false;
    let mut quiet = false;
    let mut saw_dd = false;
    let mut before_dd: Vec<String> = Vec::new();
    let mut after_dd: Vec<String> = Vec::new();

    for arg in args {
        if saw_dd {
            after_dd.push(arg.clone());
            continue;
        }
        match arg.as_str() {
            "-b" => {
                create_branch = true;
                force_create = false;
            }
            "-B" => {
                create_branch = true;
                force_create = true;
            }
            "-f" | "--force" => force = true,
            "-q" | "--quiet" => quiet = true,
            "--" => saw_dd = true,
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            t => before_dd.push(t.to_string()),
        }
    }

    if create_branch {
        if !after_dd.is_empty() {
            return Err("cannot specify pathspecs when creating a branch".to_string());
        }
        if before_dd.is_empty() || before_dd.len() > 2 {
            return Err("usage: git checkout [-b|-B] <new-branch> [<start-point>]".to_string());
        }
        let target = &before_dd[0];
        let start_point = before_dd.get(1).map(String::as_str);
        return checkout_or_switch(cwd, target, true, force_create, start_point, force, quiet);
    }

    if saw_dd && !after_dd.is_empty() {
        let repo = ops::open_repo(cwd)?;
        return match before_dd.len() {
            0 => checkout_paths_from_index(&repo, cwd, &after_dd, quiet),
            1 => checkout_paths_from_tree_spec(&repo, cwd, &before_dd[0], &after_dd, quiet),
            _ => Err("error: too many arguments before '--'".to_string()),
        };
    }

    if saw_dd {
        return match before_dd.len() {
            1 => checkout_or_switch(cwd, &before_dd[0], false, false, None, force, quiet),
            0 => Err(
                "usage: git checkout [-b|-B] <branch> | git checkout [<tree-ish>] -- <path>..."
                    .to_string(),
            ),
            _ => Err("error: too many arguments".to_string()),
        };
    }

    match before_dd.len() {
        0 => Err(
            "usage: git checkout [-b|-B] <branch> | git checkout [<tree-ish>] -- <path>..."
                .to_string(),
        ),
        1 => {
            let arg = &before_dd[0];
            let repo = ops::open_repo(cwd)?;
            let is_branch_or_commit = repo.find_branch(arg, BranchType::Local).is_ok()
                || repo
                    .revparse_single(arg)
                    .and_then(|o| o.peel_to_commit())
                    .is_ok();
            if is_branch_or_commit {
                checkout_or_switch(cwd, arg, false, false, None, force, quiet)
            } else {
                checkout_paths_from_index(&repo, cwd, &before_dd, quiet)
            }
        }
        _ => {
            let first = &before_dd[0];
            let rest = &before_dd[1..];
            let repo = ops::open_repo(cwd)?;
            let is_treeish = repo
                .revparse_single(first)
                .and_then(|o| o.peel_to_tree())
                .is_ok();
            let is_tracked_path = if let Ok(spec) = normalize_repo_pathspec(&repo, cwd, first) {
                if spec.is_empty() {
                    false
                } else {
                    let index_paths = collect_index_paths(&repo)?;
                    let dir_prefix = format!("{}/", spec);
                    index_paths
                        .iter()
                        .any(|p| p == &spec || p.starts_with(&dir_prefix))
                }
            } else {
                false
            };

            if is_treeish && is_tracked_path {
                Err(format!(
                    "error: '{}' could be both a local file and a tree-ish; please use '--' to disambiguate",
                    first
                ))
            } else if is_treeish {
                checkout_paths_from_tree_spec(&repo, cwd, first, rest, quiet)
            } else {
                checkout_paths_from_index(&repo, cwd, &before_dd, quiet)
            }
        }
    }
}

fn cmd_switch(cwd: &Path, args: &[String]) -> Result<String, String> {
    let mut create_branch = false;
    let mut force_create = false;
    let mut force = false;
    let mut quiet = false;
    let mut saw_dd = false;
    let mut positional: Vec<String> = Vec::new();

    for arg in args {
        if !saw_dd {
            match arg.as_str() {
                "-c" => {
                    create_branch = true;
                    force_create = false;
                    continue;
                }
                "-C" => {
                    create_branch = true;
                    force_create = true;
                    continue;
                }
                "-f" | "--force" => {
                    force = true;
                    continue;
                }
                "-q" | "--quiet" => {
                    quiet = true;
                    continue;
                }
                "--" => {
                    saw_dd = true;
                    continue;
                }
                s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
                _ => {}
            }
        }
        positional.push(arg.clone());
    }

    if create_branch {
        if positional.is_empty() || positional.len() > 2 {
            return Err("usage: git switch [-c|-C] <new-branch> [<start-point>]".to_string());
        }
        return checkout_or_switch(
            cwd,
            &positional[0],
            true,
            force_create,
            positional.get(1).map(String::as_str),
            force,
            quiet,
        );
    }

    if positional.len() != 1 {
        return Err("usage: git switch [-c|-C] <branch> [<start-point>]".to_string());
    }
    checkout_or_switch(cwd, &positional[0], false, false, None, force, quiet)
}

fn checkout_or_switch(
    cwd: &Path,
    target: &str,
    create_branch: bool,
    force_create: bool,
    start_point: Option<&str>,
    force: bool,
    quiet: bool,
) -> Result<String, String> {
    let repo = ops::open_repo(cwd)?;
    let make_checkout_builder = || {
        let mut cb = git2::build::CheckoutBuilder::new();
        if force {
            cb.force();
        } else {
            cb.safe();
        }
        cb
    };

    if create_branch {
        let start_commit = match start_point {
            Some(sp) => repo
                .revparse_single(sp)
                .map_err(|e| format!("failed to resolve '{}': {}", sp, e))?
                .peel_to_commit()
                .map_err(|e| format!("'{}' is not a commit: {}", sp, e))?,
            None => repo.head().and_then(|h| h.peel_to_commit()).map_err(|e| {
                format!(
                    "cannot create branch '{}' without HEAD commit: {}",
                    target, e
                )
            })?,
        };
        let existed = repo.find_branch(target, BranchType::Local).is_ok();
        if existed && !force_create {
            return Err(format!("a branch named '{}' already exists", target));
        }
        let refname = format!("refs/heads/{}", target);
        let mut cb = make_checkout_builder();
        repo.checkout_tree(start_commit.as_object(), Some(&mut cb))
            .map_err(|e| format!("failed to checkout '{}': {}", target, e))?;
        let is_current_head = force_create
            && existed
            && repo
                .head()
                .ok()
                .and_then(|h| h.name().ok().map(|n| n == refname))
                .unwrap_or(false);
        if is_current_head {
            // Update the active branch ref directly so HEAD remains symbolic even on failure.
            repo.reference(&refname, start_commit.id(), true, "checkout -B")
                .map_err(|e| format!("failed to reset branch '{}': {}", target, e))?;
        } else {
            repo.branch(target, &start_commit, force_create)
                .map_err(|e| format!("failed to create branch '{}': {}", target, e))?;
            repo.set_head(&refname)
                .map_err(|e| format!("failed to set HEAD to '{}': {}", refname, e))?;
        }
        if quiet {
            return Ok(String::new());
        }
        if force_create && existed {
            return Ok(format!("Switched to and reset branch '{}'\n", target));
        }
        return Ok(format!("Switched to a new branch '{}'\n", target));
    }

    if let Ok(branch) = repo.find_branch(target, BranchType::Local) {
        let refname = branch
            .get()
            .name()
            .map_err(|_| "invalid branch reference".to_string())?
            .to_string();
        let obj = branch
            .get()
            .peel(ObjectType::Any)
            .map_err(|e| format!("failed to peel branch '{}': {}", target, e))?;
        let mut cb = make_checkout_builder();
        repo.checkout_tree(&obj, Some(&mut cb))
            .map_err(|e| format!("failed to checkout '{}': {}", target, e))?;
        repo.set_head(&refname)
            .map_err(|e| format!("failed to update HEAD: {}", e))?;
        return if quiet {
            Ok(String::new())
        } else {
            Ok(format!("Switched to branch '{}'\n", target))
        };
    }

    let obj = repo.revparse_single(target).map_err(|e| {
        format!(
            "pathspec '{}' did not match any branch or commit ({})",
            target, e
        )
    })?;
    let commit = obj
        .peel_to_commit()
        .map_err(|e| format!("'{}' is not a commit: {}", target, e))?;
    let mut cb = make_checkout_builder();
    repo.checkout_tree(commit.as_object(), Some(&mut cb))
        .map_err(|e| format!("failed to checkout '{}': {}", target, e))?;
    repo.set_head_detached(commit.id())
        .map_err(|e| format!("failed to detach HEAD: {}", e))?;
    if quiet {
        Ok(String::new())
    } else {
        Ok(format!(
            "HEAD is now at {} {}\n",
            &commit.id().to_string()[..7],
            commit.summary().ok().flatten().unwrap_or("")
        ))
    }
}

fn resolve_optional_tree<'repo>(
    repo: &'repo Repository,
    source: Option<&str>,
    allow_unborn_head: bool,
) -> Result<Option<git2::Tree<'repo>>, String> {
    if let Some(src) = source {
        if !(src == "HEAD" && allow_unborn_head) {
            let obj = repo
                .revparse_single(src)
                .map_err(|e| format!("fatal: could not resolve '{}': {}", src, e))?;
            let tree = obj
                .peel_to_tree()
                .map_err(|e| format!("fatal: '{}' is not a tree: {}", src, e))?;
            return Ok(Some(tree));
        }
    }

    match repo.head() {
        Ok(head) => {
            let tree = head
                .peel_to_tree()
                .map_err(|e| format!("fatal: failed to peel HEAD to tree: {}", e))?;
            Ok(Some(tree))
        }
        Err(e) if e.code() == ErrorCode::UnbornBranch && allow_unborn_head => Ok(None),
        Err(e) => Err(format!("fatal: could not resolve 'HEAD': {}", e)),
    }
}

fn cmd_restore(cwd: &Path, args: &[String]) -> Result<String, String> {
    let mut worktree = false;
    let mut staged = false;
    let mut source: Option<String> = None;
    let mut saw_dd = false;
    let mut raw_paths: Vec<String> = Vec::new();

    let mut i = 0;
    while i < args.len() {
        let arg = &args[i];
        if saw_dd {
            raw_paths.push(arg.clone());
            i += 1;
            continue;
        }
        match arg.as_str() {
            "-W" | "--worktree" => worktree = true,
            "-S" | "--staged" => staged = true,
            "-s" | "--source" => {
                i += 1;
                let val = args
                    .get(i)
                    .ok_or_else(|| format!("option `{}' requires a value", arg))?;
                source = Some(val.clone());
            }
            s if s.starts_with("--source=") => {
                let val = s.strip_prefix("--source=").unwrap_or("");
                if val.is_empty() {
                    return Err("option `--source' requires a non-empty value".to_string());
                }
                source = Some(val.to_string());
            }
            // cmd_restore produces no stdout on success, so -q/--quiet is accepted as a no-op.
            "-q" | "--quiet" => {}
            "--" => saw_dd = true,
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            p => raw_paths.push(p.to_string()),
        }
        i += 1;
    }

    if raw_paths.is_empty() {
        return Err("error: you must specify path(s) to restore".to_string());
    }

    if !worktree && !staged {
        worktree = true;
        staged = false;
    }

    let repo = ops::open_repo(cwd)?;
    let specs = normalize_pathspecs(&repo, cwd, &raw_paths)?;

    // Validate both staged and worktree pathspecs before mutating the index or working tree.
    let staged_plan = if staged {
        let source_tree = resolve_optional_tree(&repo, source.as_deref(), source.is_none())?;
        let candidates = collect_tree_and_index_paths(&repo, source_tree.as_ref())?;
        let matched = match_pathspecs(&candidates, &specs)?;
        Some((source_tree, matched))
    } else {
        None
    };

    let worktree_plan = if worktree {
        if source.is_some() || staged {
            let source_tree = resolve_optional_tree(&repo, source.as_deref(), false)?
                .ok_or_else(|| "fatal: could not resolve source tree".to_string())?;
            let candidates = collect_tree_paths(&source_tree)?;
            let matched = match_pathspecs(&candidates, &specs)?;
            Some((Some(source_tree), matched))
        } else {
            let candidates = collect_index_paths(&repo)?;
            let matched = match_pathspecs(&candidates, &specs)?;
            Some((None, matched))
        }
    } else {
        None
    };

    if let Some((source_tree, matched)) = staged_plan {
        update_index_paths_from_tree(&repo, source_tree.as_ref(), &matched)?;
    }

    if let Some((source_tree, matched)) = worktree_plan {
        if let Some(ref tree) = source_tree {
            checkout_exact_paths_from_tree(&repo, tree, &matched)?;
        } else {
            checkout_exact_paths_from_index(&repo, &matched)?;
        }
    }

    Ok(String::new())
}

fn cmd_worktree(cwd: &Path, args: &[String]) -> Result<String, String> {
    let sub = args
        .first()
        .map(String::as_str)
        .ok_or_else(|| "usage: git worktree <list|add|remove|prune>".to_string())?;
    let rest = &args[1..];

    match sub {
        "list" => {
            let porcelain = rest.iter().any(|a| a == "--porcelain");
            let worktrees = ops::worktree_list(cwd)?;
            let mut out = String::new();
            for wt in worktrees {
                if porcelain {
                    out.push_str(&format!("worktree {}\n", wt.path));
                    if let Some(ref oid) = wt.head_oid {
                        out.push_str(&format!("HEAD {}\n", oid));
                    }
                    if let Some(ref branch) = wt.branch {
                        out.push_str(&format!("branch refs/heads/{}\n", branch));
                    } else {
                        out.push_str("detached\n");
                    }
                    if wt.is_locked {
                        out.push_str("locked\n");
                    }
                    out.push('\n');
                } else {
                    let short_oid = wt
                        .head_oid
                        .as_deref()
                        .map(|s| &s[..s.len().min(7)])
                        .unwrap_or("0000000");
                    let branch_label = wt
                        .branch
                        .as_deref()
                        .map(|b| format!("[{}]", b))
                        .unwrap_or_else(|| "(detached HEAD)".to_string());
                    out.push_str(&format!("{}  {} {}\n", wt.path, short_oid, branch_label));
                }
            }
            Ok(out)
        }
        "add" => {
            let mut new_branch: Option<String> = None;
            let mut positional: Vec<String> = Vec::new();
            let mut i = 0;
            while i < rest.len() {
                match rest[i].as_str() {
                    "-b" | "-B" => {
                        i += 1;
                        let b = rest
                            .get(i)
                            .ok_or_else(|| "option `-b' requires a branch name".to_string())?;
                        new_branch = Some(b.clone());
                    }
                    "-f" | "--force" | "--detach" => {}
                    s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
                    p => positional.push(p.to_string()),
                }
                i += 1;
            }

            let raw_path = positional.first().ok_or_else(|| {
                "usage: git worktree add [-b <branch>] <path> [<commit-ish>]".to_string()
            })?;
            let wt_path = resolve_path(cwd, raw_path);
            let commit_ish = positional.get(1).cloned();

            let base_name = wt_path
                .file_name()
                .and_then(|n| n.to_str())
                .filter(|n| !n.is_empty())
                .unwrap_or("worktree")
                .to_string();

            let existing = ops::worktree_list(cwd)?;
            let mut wt_admin_name = base_name.clone();
            let mut suffix = 1usize;
            while existing
                .iter()
                .any(|w| !w.is_main && w.name == wt_admin_name)
            {
                wt_admin_name = format!("{}-{}", base_name, suffix);
                suffix += 1;
            }

            let (branch_name, create_branch) = if let Some(b) = new_branch {
                (b, true)
            } else if let Some(c) = commit_ish {
                (c, false)
            } else {
                let repo = ops::open_repo(cwd)?;
                let main_repo = ops::open_main_repo(&repo)?;
                let exists = main_repo.find_branch(&base_name, BranchType::Local).is_ok();
                (base_name, !exists)
            };

            ops::worktree_add(cwd, &wt_admin_name, &wt_path, &branch_name, create_branch)?;
            Ok(format!("Preparing worktree (branch '{}')\n", branch_name))
        }
        "remove" => {
            let mut force = false;
            let mut target: Option<String> = None;
            for arg in rest {
                match arg.as_str() {
                    "-f" | "--force" => force = true,
                    s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
                    t => target = Some(t.to_string()),
                }
            }
            let target = target
                .ok_or_else(|| "usage: git worktree remove [--force] <worktree>".to_string())?;
            let resolved = if resolve_path(cwd, &target).exists() {
                resolve_path(cwd, &target).to_string_lossy().into_owned()
            } else {
                target
            };
            ops::worktree_remove(cwd, &resolved, force)?;
            Ok(String::new())
        }
        "prune" => {
            let pruned = ops::worktree_prune(cwd)?;
            if pruned.is_empty() {
                Ok(String::new())
            } else {
                Ok(pruned
                    .into_iter()
                    .map(|n| format!("Removing worktrees/{}\n", n))
                    .collect())
            }
        }
        other => Err(format!("unknown worktree subcommand '{}'", other)),
    }
}

fn cmd_remote(cwd: &Path, args: &[String]) -> Result<String, String> {
    let repo = ops::open_repo(cwd)?;
    if args.is_empty() || args == ["-v"] || args == ["--verbose"] {
        let verbose = args.iter().any(|a| a == "-v" || a == "--verbose");
        let remotes = repo
            .remotes()
            .map_err(|e| format!("failed to list remotes: {}", e))?;
        let mut out = String::new();
        for name in remotes.iter().flatten().flatten() {
            if verbose {
                if let Ok(r) = repo.find_remote(name) {
                    let fetch_url = r.url().ok().unwrap_or("");
                    let push_url = r.pushurl().ok().flatten().unwrap_or(fetch_url);
                    out.push_str(&format!("{}\t{} (fetch)\n", name, fetch_url));
                    out.push_str(&format!("{}\t{} (push)\n", name, push_url));
                }
            } else {
                out.push_str(&format!("{}\n", name));
            }
        }
        return Ok(out);
    }

    match args[0].as_str() {
        "add" => {
            let name = args
                .get(1)
                .ok_or_else(|| "usage: git remote add <name> <url>".to_string())?;
            let url = args
                .get(2)
                .ok_or_else(|| "usage: git remote add <name> <url>".to_string())?;
            repo.remote(name, url)
                .map_err(|e| format!("failed to add remote '{}': {}", name, e))?;
            Ok(String::new())
        }
        "remove" | "rm" => {
            let name = args
                .get(1)
                .ok_or_else(|| "usage: git remote remove <name>".to_string())?;
            repo.remote_delete(name)
                .map_err(|e| format!("failed to remove remote '{}': {}", name, e))?;
            Ok(String::new())
        }
        "get-url" => {
            let name = args
                .get(1)
                .ok_or_else(|| "usage: git remote get-url <name>".to_string())?;
            let remote = repo
                .find_remote(name)
                .map_err(|e| format!("No such remote '{}': {}", name, e))?;
            let url = remote
                .url()
                .map_err(|_| format!("remote '{}' has no URL", name))?;
            Ok(format!("{}\n", url))
        }
        other => Err(format!("unknown remote subcommand '{}'", other)),
    }
}

fn cmd_fetch(cwd: &Path, args: &[String], auth: &AuthConfig) -> Result<String, String> {
    let mut positional: Vec<String> = Vec::new();
    for arg in args {
        if !arg.starts_with('-') {
            positional.push(arg.clone());
        }
    }
    let remote_name = positional.first().map(String::as_str).unwrap_or("origin");
    let refspecs: Vec<&str> = positional.iter().skip(1).map(String::as_str).collect();

    let repo = ops::open_repo(cwd)?;
    let _ = ensure_safe_repo_origin_url(&repo, remote_name, auth)?;
    let mut remote = repo
        .find_remote(remote_name)
        .map_err(|e| format!("failed to find remote '{}': {}", remote_name, e))?;
    let mut opts = remote::make_fetch_options(auth);
    remote
        .fetch(&refspecs, Some(&mut opts), None)
        .map_err(|e| format!("fetch from '{}' failed: {}", remote_name, e))?;
    Ok(String::new())
}

fn cmd_pull(
    cwd: &Path,
    args: &[String],
    auth: &AuthConfig,
    config_overrides: &HashMap<String, String>,
) -> Result<String, String> {
    let mut positional: Vec<String> = Vec::new();
    for arg in args {
        if !arg.starts_with('-') {
            positional.push(arg.clone());
        }
    }

    let repo = ops::open_repo(cwd)?;
    let (current_branch, _, is_detached) = ops::head_info(&repo);
    if is_detached {
        return Err("You are not currently on a branch.".to_string());
    }

    let remote_name = positional.first().map(String::as_str).unwrap_or("origin");
    let branch_name = positional
        .get(1)
        .map(String::as_str)
        .unwrap_or(current_branch.as_str());

    let _ = ensure_safe_repo_origin_url(&repo, remote_name, auth)?;
    let mut remote = repo
        .find_remote(remote_name)
        .map_err(|e| format!("failed to find remote '{}': {}", remote_name, e))?;
    let mut opts = remote::make_fetch_options(auth);
    remote
        .fetch(&[branch_name], Some(&mut opts), None)
        .map_err(|e| format!("fetch during pull failed: {}", e))?;

    let fetch_head = repo
        .find_reference("FETCH_HEAD")
        .map_err(|e| format!("failed to find FETCH_HEAD: {}", e))?;
    let fetch_commit = repo
        .reference_to_annotated_commit(&fetch_head)
        .map_err(|e| format!("failed to resolve FETCH_HEAD: {}", e))?;

    let (analysis, _) = repo
        .merge_analysis(&[&fetch_commit])
        .map_err(|e| format!("merge analysis failed: {}", e))?;

    if analysis.is_up_to_date() {
        return Ok("Already up to date.\n".to_string());
    }

    if analysis.is_fast_forward() || analysis.is_unborn() {
        let refname = format!("refs/heads/{}", current_branch);
        if let Ok(mut reference) = repo.find_reference(&refname) {
            reference
                .set_target(fetch_commit.id(), "pull: fast-forward")
                .map_err(|e| format!("failed to update '{}': {}", refname, e))?;
        } else {
            repo.reference(&refname, fetch_commit.id(), true, "pull: unborn")
                .map_err(|e| format!("failed to create '{}': {}", refname, e))?;
        }
        repo.set_head(&refname)
            .map_err(|e| format!("failed to set HEAD: {}", e))?;
        repo.checkout_head(Some(git2::build::CheckoutBuilder::default().force()))
            .map_err(|e| format!("failed to checkout fast-forward: {}", e))?;
        return Ok(format!(
            "Updating to {}\nFast-forward\n",
            &fetch_commit.id().to_string()[..7]
        ));
    }

    if analysis.is_normal() {
        let head_commit = repo
            .head()
            .and_then(|h| h.peel_to_commit())
            .map_err(|e| format!("failed to resolve HEAD commit: {}", e))?;
        let remote_commit = repo
            .find_commit(fetch_commit.id())
            .map_err(|e| format!("failed to find fetched commit: {}", e))?;
        repo.merge(&[&fetch_commit], None, None)
            .map_err(|e| format!("merge failed: {}", e))?;
        let mut index = repo
            .index()
            .map_err(|e| format!("failed to open index after merge: {}", e))?;
        if index.has_conflicts() {
            return Err(
                "CONFLICT: automatic merge failed; fix conflicts and commit the result."
                    .to_string(),
            );
        }
        let tree_oid = index
            .write_tree()
            .map_err(|e| format!("failed to write merge tree: {}", e))?;
        let tree = repo
            .find_tree(tree_oid)
            .map_err(|e| format!("failed to load merge tree: {}", e))?;
        let sig = default_signature(&repo, config_overrides)?;
        let msg = format!("Merge branch '{}' of {}", branch_name, remote_name);
        repo.commit(
            Some("HEAD"),
            &sig,
            &sig,
            &msg,
            &tree,
            &[&head_commit, &remote_commit],
        )
        .map_err(|e| format!("failed to commit merge: {}", e))?;
        repo.cleanup_state()
            .map_err(|e| format!("failed to clean merge state: {}", e))?;
        return Ok("Merge made by the 'ort' strategy.\n".to_string());
    }

    Err("pull failed: unsupported merge analysis state".to_string())
}

fn cmd_push(cwd: &Path, args: &[String], auth: &AuthConfig) -> Result<String, String> {
    let mut set_upstream = false;
    let mut force = false;
    let mut positional: Vec<String> = Vec::new();

    for arg in args {
        match arg.as_str() {
            "-u" | "--set-upstream" => set_upstream = true,
            "-f" | "--force" | "--force-with-lease" => force = true,
            s if s.starts_with("--force-with-lease=") => force = true,
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            p => positional.push(p.to_string()),
        }
    }

    let repo = ops::open_repo(cwd)?;
    let (current_branch, _, is_detached) = ops::head_info(&repo);
    let remote_name = positional.first().map(String::as_str).unwrap_or("origin");
    let url = ensure_safe_repo_origin_url(&repo, remote_name, auth)?;

    let refspec = if let Some(spec) = positional.get(1) {
        if spec.contains(':') {
            spec.clone()
        } else {
            format!("refs/heads/{}:refs/heads/{}", spec, spec)
        }
    } else {
        if is_detached {
            return Err("cannot push detached HEAD without an explicit refspec".to_string());
        }
        format!(
            "refs/heads/{}:refs/heads/{}",
            current_branch, current_branch
        )
    };

    let final_refspec = if force && !refspec.starts_with('+') {
        format!("+{}", refspec)
    } else {
        refspec
    };

    let mut remote = repo
        .find_remote(remote_name)
        .map_err(|e| format!("failed to find remote '{}': {}", remote_name, e))?;
    let mut opts = remote::make_push_options(auth);
    remote
        .push(&[final_refspec.as_str()], Some(&mut opts))
        .map_err(|e| format!("push to '{}' failed: {}", url, e))?;

    if set_upstream && !is_detached {
        let mut cfg = repo
            .config()
            .map_err(|e| format!("failed to open git config: {}", e))?;
        let remote_key = format!("branch.{}.remote", current_branch);
        let merge_key = format!("branch.{}.merge", current_branch);
        let merge_val = format!("refs/heads/{}", current_branch);
        let _ = cfg.set_str(&remote_key, remote_name);
        let _ = cfg.set_str(&merge_key, &merge_val);
    }

    Ok(format!("To {}\n * [pushed] {}\n", url, final_refspec))
}

fn cmd_rev_parse(cwd: &Path, args: &[String]) -> Result<String, String> {
    let repo = ops::open_repo(cwd)?;
    let mut abbrev_ref = false;
    let mut short = false;
    let mut targets: Vec<String> = Vec::new();

    for arg in args {
        match arg.as_str() {
            "--show-toplevel" => {
                let top = repo
                    .workdir()
                    .unwrap_or_else(|| repo.path())
                    .to_string_lossy();
                let trimmed = if top.len() > 1 {
                    top.trim_end_matches('/')
                } else {
                    top.as_ref()
                };
                return Ok(format!("{}\n", trimmed));
            }
            "--git-dir" => {
                return Ok(format!("{}\n", repo.path().display()));
            }
            "--git-common-dir" => {
                return Ok(format!("{}\n", repo.commondir().display()));
            }
            "--is-inside-work-tree" => {
                return Ok(format!("{}\n", !repo.is_bare()));
            }
            "--abbrev-ref" => abbrev_ref = true,
            "--short" => short = true,
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            t => targets.push(t.to_string()),
        }
    }

    if targets.is_empty() {
        return Err("usage: git rev-parse <args>".to_string());
    }

    let mut out = String::new();
    for target in targets {
        if abbrev_ref && target == "HEAD" {
            let (branch, _, _) = ops::head_info(&repo);
            out.push_str(&format!("{}\n", branch));
            continue;
        }
        let obj = repo
            .revparse_single(&target)
            .map_err(|e| format!("ambiguous argument '{}': {}", target, e))?;
        let oid = obj.id().to_string();
        if short {
            out.push_str(&format!("{}\n", &oid[..7.min(oid.len())]));
        } else {
            out.push_str(&format!("{}\n", oid));
        }
    }

    Ok(out)
}

fn cmd_tag(cwd: &Path, args: &[String]) -> Result<String, String> {
    let repo = ops::open_repo(cwd)?;
    if args.is_empty() || args == ["-l"] || args == ["--list"] {
        let tags = repo
            .tag_names(None)
            .map_err(|e| format!("failed to list tags: {}", e))?;
        let mut out = String::new();
        for name in tags.iter().flatten().flatten() {
            out.push_str(&format!("{}\n", name));
        }
        return Ok(out);
    }

    if args[0] == "-d" || args[0] == "--delete" {
        let name = args
            .get(1)
            .ok_or_else(|| "usage: git tag -d <tagname>".to_string())?;
        repo.tag_delete(name)
            .map_err(|e| format!("failed to delete tag '{}': {}", name, e))?;
        return Ok(format!("Deleted tag '{}'\n", name));
    }

    let tag_name = &args[0];
    let target_spec = args.get(1).map(String::as_str).unwrap_or("HEAD");
    let obj = repo
        .revparse_single(target_spec)
        .map_err(|e| format!("failed to resolve '{}': {}", target_spec, e))?;
    repo.tag_lightweight(tag_name, &obj, false)
        .map_err(|e| format!("failed to create tag '{}': {}", tag_name, e))?;
    Ok(String::new())
}

fn cmd_reset(cwd: &Path, args: &[String]) -> Result<String, String> {
    let mut mode = ResetType::Mixed;
    let mut saw_dd = false;
    let mut before_dd: Vec<String> = Vec::new();
    let mut after_dd: Vec<String> = Vec::new();

    for arg in args {
        if saw_dd {
            after_dd.push(arg.clone());
            continue;
        }
        match arg.as_str() {
            "--soft" => mode = ResetType::Soft,
            "--mixed" => mode = ResetType::Mixed,
            "--hard" => mode = ResetType::Hard,
            "--" => saw_dd = true,
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            t => before_dd.push(t.to_string()),
        }
    }

    let repo = ops::open_repo(cwd)?;

    let is_unborn_head = matches!(repo.head(), Err(ref e) if e.code() == ErrorCode::UnbornBranch);
    let is_rev = |spec: &str| -> bool {
        repo.revparse_single(spec).is_ok() || (spec == "HEAD" && is_unborn_head)
    };

    let pathspec_reset: Option<(Option<String>, Vec<String>)> = if saw_dd && !after_dd.is_empty() {
        match before_dd.len() {
            0 => Some((None, after_dd)),
            1 => Some((Some(before_dd[0].clone()), after_dd)),
            _ => return Err("error: too many arguments before '--'".to_string()),
        }
    } else if saw_dd {
        if before_dd.len() > 1 {
            return Err("error: too many arguments".to_string());
        }
        None
    } else if before_dd.is_empty() {
        None
    } else if before_dd.len() == 1 {
        if is_rev(&before_dd[0]) {
            None
        } else {
            Some((None, before_dd.clone()))
        }
    } else if is_rev(&before_dd[0]) {
        Some((Some(before_dd[0].clone()), before_dd[1..].to_vec()))
    } else {
        Some((None, before_dd.clone()))
    };

    if let Some((tree_spec, raw_paths)) = pathspec_reset {
        if mode != ResetType::Mixed {
            return Err("Cannot do soft/hard reset with paths.".to_string());
        }
        let allow_unborn = tree_spec.is_none() || tree_spec.as_deref() == Some("HEAD");
        let source_tree = resolve_optional_tree(&repo, tree_spec.as_deref(), allow_unborn)?;
        let specs = normalize_pathspecs(&repo, cwd, &raw_paths)?;
        let candidates = collect_tree_and_index_paths(&repo, source_tree.as_ref())?;
        let matched = match_pathspecs(&candidates, &specs)?;
        update_index_paths_from_tree(&repo, source_tree.as_ref(), &matched)?;
        return Ok(String::new());
    }

    let spec = before_dd.first().map(String::as_str).unwrap_or("HEAD");
    let obj = repo
        .revparse_single(spec)
        .map_err(|e| format!("failed to resolve '{}': {}", spec, e))?;
    repo.reset(&obj, mode, None)
        .map_err(|e| format!("reset failed: {}", e))?;

    let commit = obj.peel_to_commit().ok();
    if let Some(c) = commit {
        Ok(format!(
            "HEAD is now at {} {}\n",
            &c.id().to_string()[..7],
            c.summary().ok().flatten().unwrap_or("")
        ))
    } else {
        Ok(String::new())
    }
}

fn cmd_stash(
    cwd: &Path,
    args: &[String],
    config_overrides: &HashMap<String, String>,
) -> Result<String, String> {
    let mut repo = ops::open_repo(cwd)?;
    let sub = args.first().map(String::as_str).unwrap_or("push");

    match sub {
        "push" | "save" => {
            let mut msg: Option<String> = None;
            let mut i = 1;
            while i < args.len() {
                if args[i] == "-m" || args[i] == "--message" {
                    i += 1;
                    msg = args.get(i).cloned();
                } else if !args[i].starts_with('-') && sub == "save" && msg.is_none() {
                    msg = Some(args[i].clone());
                }
                i += 1;
            }
            let sig = default_signature(&repo, config_overrides)?;
            let mut opts = StatusOptions::new();
            opts.include_untracked(false);
            let has_changes = repo
                .statuses(Some(&mut opts))
                .map(|s| !s.is_empty())
                .unwrap_or(false);
            if !has_changes {
                return Ok("No local changes to save\n".to_string());
            }
            let stash_msg = msg.as_deref().unwrap_or("WIP");
            let oid = repo
                .stash_save(&sig, stash_msg, Some(StashFlags::DEFAULT))
                .map_err(|e| format!("stash save failed: {}", e))?;
            Ok(format!(
                "Saved working directory and index state ({})\n",
                &oid.to_string()[..7]
            ))
        }
        "pop" => {
            repo.stash_pop(0, None)
                .map_err(|e| format!("stash pop failed: {}", e))?;
            Ok("Dropped refs/stash@{0}\n".to_string())
        }
        "apply" => {
            repo.stash_apply(0, None)
                .map_err(|e| format!("stash apply failed: {}", e))?;
            Ok(String::new())
        }
        "drop" => {
            repo.stash_drop(0)
                .map_err(|e| format!("stash drop failed: {}", e))?;
            Ok("Dropped refs/stash@{0}\n".to_string())
        }
        "list" => {
            let mut lines: Vec<String> = Vec::new();
            repo.stash_foreach(|index: usize, name: &str, _oid: &Oid| {
                lines.push(format!("stash@{{{}}}: {}\n", index, name));
                true
            })
            .map_err(|e| format!("stash list failed: {}", e))?;
            Ok(lines.concat())
        }
        other => Err(format!("unknown stash subcommand '{}'", other)),
    }
}
