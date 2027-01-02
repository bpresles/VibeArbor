use crate::cli_inspect::{
    self, current_local_branch_name, diff_commit_against_parent, format_diff_output,
    resolve_rev_single, resolve_upstream_full_ref, resolve_upstream_ref,
    translate_upstream_in_spec, DiffOutputFormat,
};
use crate::models::GitFileChangeStatus;
use crate::ops;
use crate::remote::{self, AuthConfig};
use git2::{
    build::{CheckoutBuilder, RepoBuilder},
    AnnotatedCommit, AutotagOption, BranchType, Commit, DiffOptions, ErrorCode, FetchPrune,
    IndexAddOption, IndexEntry, IndexTime, ObjectType, Oid, Pathspec, PathspecFlags, Rebase,
    RebaseOptions, Repository, RepositoryInitOptions, RepositoryState, ResetType, Signature,
    StashApplyOptions, StashFlags, Status, StatusOptions, TreeWalkMode, TreeWalkResult,
};
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::path::{Component, Path, PathBuf};

#[derive(Debug, Clone, Copy)]
pub struct CliOptions {
    pub stdout_is_tty: bool,
    pub no_color: bool,
    pub term_cols: u16,
    pub pager_policy: u8,
}

impl Default for CliOptions {
    fn default() -> Self {
        Self {
            stdout_is_tty: false,
            no_color: false,
            term_cols: 80,
            pager_policy: 0,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ColorWhen {
    Never,
    Auto,
    Always,
}

pub(crate) fn parse_color_when(raw: &str) -> Option<ColorWhen> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "always" => Some(ColorWhen::Always),
        "auto" | "true" | "yes" | "1" => Some(ColorWhen::Auto),
        "never" | "false" | "no" | "0" => Some(ColorWhen::Never),
        _ => None,
    }
}

pub(crate) fn parse_color_arg(arg: &str) -> Result<Option<ColorWhen>, String> {
    match arg {
        "--color" => Ok(Some(ColorWhen::Always)),
        "--no-color" => Ok(Some(ColorWhen::Never)),
        s if s.starts_with("--color=") => {
            let val = s.strip_prefix("--color=").unwrap_or("");
            parse_color_when(val).map(Some).ok_or_else(|| {
                format!(
                    "option `--color' expects \"always\", \"auto\", or \"never\", got \"{}\"",
                    val
                )
            })
        }
        _ => Ok(None),
    }
}

pub(crate) fn resolve_color(
    repo: Option<&Repository>,
    config_overrides: &HashMap<String, String>,
    subcmd_key: &str,
    cli_flag: Option<ColorWhen>,
    opts: CliOptions,
) -> bool {
    let mut when = ColorWhen::Auto;

    if let Some(cfg) = repo.and_then(|r| r.config().ok()) {
        if let Some(parsed) = cfg
            .get_string("color.ui")
            .ok()
            .and_then(|v| parse_color_when(&v))
        {
            when = parsed;
        }
        let sub_key = format!("color.{}", subcmd_key);
        if let Some(parsed) = cfg
            .get_string(&sub_key)
            .ok()
            .and_then(|v| parse_color_when(&v))
        {
            when = parsed;
        }
    }

    if let Some(parsed) = config_overrides
        .get("color.ui")
        .and_then(|v| parse_color_when(v))
    {
        when = parsed;
    }
    let sub_key = format!("color.{}", subcmd_key);
    if let Some(parsed) = config_overrides
        .get(&sub_key)
        .and_then(|v| parse_color_when(v))
    {
        when = parsed;
    }

    if let Some(flag) = cli_flag {
        when = flag;
    }

    match when {
        ColorWhen::Always => true,
        ColorWhen::Never => false,
        ColorWhen::Auto => opts.stdout_is_tty && !opts.no_color,
    }
}

fn parse_pager_setting(raw: &str) -> Option<bool> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "false" | "0" | "no" | "off" | "" | "cat" => Some(false),
        "true" | "1" | "yes" | "on" => Some(true),
        _ => None,
    }
}

#[derive(Debug, Clone)]
pub struct CliOutput {
    pub exit_code: i32,
    pub stdout: String,
    pub stderr: String,
    pub wants_pager: bool,
}

impl CliOutput {
    pub fn ok(stdout: impl Into<String>) -> Self {
        Self {
            exit_code: 0,
            stdout: stdout.into(),
            stderr: String::new(),
            wants_pager: false,
        }
    }

    pub fn err(code: i32, stderr: impl Into<String>) -> Self {
        Self {
            exit_code: code,
            stdout: String::new(),
            stderr: stderr.into(),
            wants_pager: false,
        }
    }
}

pub fn version_string() -> String {
    let ver = git2::Version::get();
    format!(
        "vibearbor-git {} (https={}, ssh={})",
        env!("CARGO_PKG_VERSION"),
        if ver.https() { "yes" } else { "no" },
        if ver.ssh() { "yes" } else { "no" }
    )
}

fn wrap_str(res: Result<String, String>) -> Result<CliOutput, String> {
    res.map(CliOutput::ok)
}

fn help_string() -> String {
    format!(
        "{}\n\nSupported commands:\n  \
         init, clone, status, diff, diff-tree, show, log, rev-list, merge-base,\n  \
         cat-file, ls-files, ls-tree, config, rev-parse, symbolic-ref,\n  \
         add, rm, commit, branch, checkout, switch, restore, tag, reset,\n  \
         merge, rebase, cherry-pick, clean, stash, worktree, remote, fetch, pull, push,\n  \\
         write-tree, read-tree, commit-tree\n",
        version_string()
    )
}

#[allow(dead_code)]
pub fn execute_cli(args: &[String], cwd: &Path, auth: &AuthConfig) -> CliOutput {
    execute_cli_with_options(args, cwd, auth, CliOptions::default())
}

pub fn execute_cli_with_options(
    args: &[String],
    cwd: &Path,
    auth: &AuthConfig,
    opts: CliOptions,
) -> CliOutput {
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
    let mut pager_override: Option<bool> = None;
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
            "-p" | "--paginate" => {
                pager_override = Some(true);
                idx += 1;
            }
            "-P" | "--no-pager" => {
                pager_override = Some(false);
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
    let mut default_paginate = false;

    let res: Result<CliOutput, String> = match cmd {
        "init" => wrap_str(cmd_init(&effective_cwd, rest, &config_overrides)),
        "clone" => wrap_str(cmd_clone(&effective_cwd, rest, auth)),
        "status" => wrap_str(cmd_status(&effective_cwd, rest, &config_overrides, opts)),
        "diff" => {
            default_paginate = true;
            cli_inspect::cmd_diff(&effective_cwd, rest, &config_overrides, opts)
        }
        "diff-tree" => {
            default_paginate = true;
            cli_inspect::cmd_diff_tree(&effective_cwd, rest, &config_overrides, opts)
        }
        "show" => {
            default_paginate = true;
            cli_inspect::cmd_show(&effective_cwd, rest, &config_overrides, opts)
        }
        "log" => {
            default_paginate = true;
            cli_inspect::cmd_log(&effective_cwd, rest, &config_overrides, opts)
        }
        "rev-list" => cli_inspect::cmd_rev_list(&effective_cwd, rest),
        "merge-base" => cli_inspect::cmd_merge_base(&effective_cwd, rest),
        "cat-file" => cli_inspect::cmd_cat_file(&effective_cwd, rest),
        "ls-files" => cli_inspect::cmd_ls_files(&effective_cwd, rest),
        "ls-tree" => cli_inspect::cmd_ls_tree(&effective_cwd, rest),
        "config" => cli_inspect::cmd_config(&effective_cwd, rest),
        "symbolic-ref" => cli_inspect::cmd_symbolic_ref(&effective_cwd, rest),
        "write-tree" => cli_inspect::cmd_write_tree(&effective_cwd, rest),
        "read-tree" => cli_inspect::cmd_read_tree(&effective_cwd, rest),
        "commit-tree" => cli_inspect::cmd_commit_tree(&effective_cwd, rest, &config_overrides),
        "add" => wrap_str(cmd_add(&effective_cwd, rest)),
        "rm" => wrap_str(cmd_rm(&effective_cwd, rest)),
        "commit" => wrap_str(cmd_commit(&effective_cwd, rest, &config_overrides)),
        "branch" => cmd_branch(&effective_cwd, rest, &config_overrides, opts).map(|(s, pag)| {
            default_paginate = pag;
            CliOutput::ok(s)
        }),
        "checkout" => wrap_str(cmd_checkout(&effective_cwd, rest)),
        "switch" => wrap_str(cmd_switch(&effective_cwd, rest)),
        "restore" => wrap_str(cmd_restore(&effective_cwd, rest)),
        "worktree" => wrap_str(cmd_worktree(&effective_cwd, rest)),
        "remote" => wrap_str(cmd_remote(&effective_cwd, rest)),
        "fetch" => wrap_str(cmd_fetch(&effective_cwd, rest, auth)),
        "pull" => wrap_str(cmd_pull(&effective_cwd, rest, auth, &config_overrides)),
        "push" => wrap_str(cmd_push(&effective_cwd, rest, auth)),
        "merge" => wrap_str(cmd_merge(&effective_cwd, rest, &config_overrides)),
        "rebase" => wrap_str(cmd_rebase(&effective_cwd, rest, &config_overrides)),
        "cherry-pick" => wrap_str(cmd_cherry_pick(&effective_cwd, rest, &config_overrides)),
        "clean" => wrap_str(cmd_clean(&effective_cwd, rest)),
        "rev-parse" => cmd_rev_parse(&effective_cwd, rest),
        "tag" => cmd_tag(&effective_cwd, rest, &config_overrides, opts).map(|(s, pag)| {
            default_paginate = pag;
            CliOutput::ok(s)
        }),
        "reset" => wrap_str(cmd_reset(&effective_cwd, rest)),
        "stash" => cmd_stash(&effective_cwd, rest, &config_overrides, opts).map(|(s, pag)| {
            default_paginate = pag;
            CliOutput::ok(s)
        }),
        "--help" | "-h" | "help" => Ok(CliOutput::ok(help_string())),
        other => Err(format!("git: '{}' is not a git command.\n", other)),
    };

    let mut out = match res {
        Ok(out) => out,
        Err(msg) => {
            let formatted = if msg.ends_with('\n') {
                msg
            } else {
                format!("{}\n", msg)
            };
            CliOutput::err(1, formatted)
        }
    };

    if opts.stdout_is_tty
        && !out.stdout.is_empty()
        && (out.exit_code == 0 || (cmd == "diff" && out.exit_code == 1 && out.stderr.is_empty()))
    {
        let repo_opt = ops::open_repo(&effective_cwd).ok();
        let core_pager = config_overrides.get("core.pager").cloned().or_else(|| {
            repo_opt
                .as_ref()
                .and_then(|r| r.config().ok())
                .and_then(|c| c.get_string("core.pager").ok())
        });
        let core_pager_trimmed = core_pager.as_deref().map(str::trim);
        let core_pager_disabled = matches!(core_pager_trimmed, Some("" | "cat"));
        let core_pager_enabled = core_pager_trimmed.is_some_and(|v| !v.is_empty() && v != "cat");

        // Precedence: GIT_PAGER (policy 1/2) > core.pager > PAGER (policy 3) > default (0)
        let env_and_core_allows_pager = match opts.pager_policy {
            1 => true,
            2 => false,
            3 => core_pager_enabled,
            _ => !core_pager_disabled,
        };

        out.wants_pager = match pager_override {
            Some(false) => false,
            Some(true) => env_and_core_allows_pager,
            None => {
                let mut paginate = default_paginate;
                let pager_key = format!("pager.{}", cmd);
                if let Some(repo_val) = repo_opt
                    .as_ref()
                    .and_then(|r| r.config().ok())
                    .and_then(|c| c.get_string(&pager_key).ok())
                {
                    if let Some(b) = parse_pager_setting(&repo_val) {
                        paginate = b;
                    }
                }
                if let Some(override_val) = config_overrides.get(&pager_key) {
                    if let Some(b) = parse_pager_setting(override_val) {
                        paginate = b;
                    }
                }
                paginate && env_and_core_allows_pager
            }
        };
    }

    out
}

pub(crate) fn resolve_path(cwd: &Path, raw: &str) -> PathBuf {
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
    if cli_inspect::is_dangerous_git_config_key(key)
        && !cli_inspect::is_safe_ephemeral_pager_override(key, &val)
    {
        return Err(format!(
            "error: security-sensitive git config override '-c {}' is prohibited in VibeArbor\n",
            key
        ));
    }
    overrides.insert(key.to_ascii_lowercase(), val);
    Ok(())
}

pub(crate) fn default_signature(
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

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum UntrackedMode {
    No,
    Normal,
    All,
}

fn cmd_status(
    cwd: &Path,
    args: &[String],
    config_overrides: &HashMap<String, String>,
    cli_opts: CliOptions,
) -> Result<String, String> {
    let mut porcelain = false;
    let mut short_format = false;
    let mut show_branch = false;
    let mut show_ignored = false;
    let mut untracked = UntrackedMode::All;
    let mut color_flag: Option<ColorWhen> = None;
    let mut saw_dd = false;
    let mut raw_paths: Vec<String> = Vec::new();

    for arg in args {
        if saw_dd {
            raw_paths.push(arg.clone());
            continue;
        }
        match arg.as_str() {
            "--" => saw_dd = true,
            "--porcelain" | "--porcelain=v1" => porcelain = true,
            "--short" => short_format = true,
            "--branch" => show_branch = true,
            "--ignored" => show_ignored = true,
            "--untracked-files" | "-u" => untracked = UntrackedMode::All,
            "--untracked-files=no" | "-uno" => untracked = UntrackedMode::No,
            "--untracked-files=normal" | "-unormal" => untracked = UntrackedMode::Normal,
            "--untracked-files=all" | "-uall" => untracked = UntrackedMode::All,
            s if parse_color_arg(s)?.is_some() => {
                color_flag = parse_color_arg(s)?;
            }
            s if s.starts_with("--untracked-files=") => {
                let val = s.strip_prefix("--untracked-files=").unwrap_or("");
                return Err(format!("Invalid untracked files mode '{}'", val));
            }
            s if s.starts_with("-u") && s.len() > 2 => {
                let val = s.strip_prefix("-u").unwrap_or("");
                return Err(format!("Invalid untracked files mode '{}'", val));
            }
            s if s.starts_with('-') && !s.starts_with("--") && s.len() > 1 => {
                for ch in s[1..].chars() {
                    match ch {
                        's' => short_format = true,
                        'b' => show_branch = true,
                        'u' => untracked = UntrackedMode::All,
                        _ => return Err(format!("unknown option '-{}'", ch)),
                    }
                }
            }
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            p => raw_paths.push(p.to_string()),
        }
    }

    let repo = ops::open_repo(cwd)?;
    let (branch, head_oid, is_detached) = ops::head_info(&repo);
    let is_unborn = matches!(repo.head(), Err(ref e) if e.code() == ErrorCode::UnbornBranch);
    let use_color = if porcelain {
        false
    } else {
        resolve_color(Some(&repo), config_overrides, "status", color_flag, cli_opts)
    };

    let mut opts = StatusOptions::new();
    match untracked {
        UntrackedMode::No => {
            opts.include_untracked(false);
        }
        UntrackedMode::Normal => {
            opts.include_untracked(true).recurse_untracked_dirs(false);
        }
        UntrackedMode::All => {
            opts.include_untracked(true).recurse_untracked_dirs(true);
        }
    }
    opts.renames_head_to_index(true)
        .renames_index_to_workdir(true);
    if show_ignored {
        opts.include_ignored(true);
    }
    if !raw_paths.is_empty() {
        for (_, norm) in normalize_pathspecs(&repo, cwd, &raw_paths)? {
            if !norm.is_empty() {
                opts.pathspec(&norm);
            }
        }
    }

    let statuses = repo
        .statuses(Some(&mut opts))
        .map_err(|e| format!("failed to read repository status: {}", e))?;

    if porcelain || short_format {
        let mut by_path: BTreeMap<String, (char, char)> = BTreeMap::new();
        for entry in statuses.iter() {
            let st = entry.status();
            let path = entry.path().ok().unwrap_or_default().to_string();
            if path.is_empty() {
                continue;
            }
            if st.is_ignored() {
                if show_ignored {
                    by_path.insert(path, ('!', '!'));
                }
                continue;
            }
            if st.contains(Status::CONFLICTED) {
                by_path.insert(path, ('U', 'U'));
                continue;
            }
            let x = if st.contains(Status::INDEX_NEW) {
                'A'
            } else if st.contains(Status::INDEX_RENAMED) {
                'R'
            } else if st.contains(Status::INDEX_DELETED) {
                'D'
            } else if st.contains(Status::INDEX_MODIFIED) || st.contains(Status::INDEX_TYPECHANGE) {
                'M'
            } else {
                ' '
            };
            let y = if st.contains(Status::WT_NEW) {
                '?'
            } else if st.contains(Status::WT_RENAMED) {
                'R'
            } else if st.contains(Status::WT_DELETED) {
                'D'
            } else if st.contains(Status::WT_MODIFIED) || st.contains(Status::WT_TYPECHANGE) {
                'M'
            } else {
                ' '
            };
            if x == ' ' && y == '?' {
                by_path.insert(path, ('?', '?'));
            } else if x != ' ' || y != ' ' {
                by_path.insert(path, (x, y));
            }
        }

        let mut out = String::new();
        if show_branch {
            out.push_str(&format_branch_header_porcelain(
                &repo,
                &branch,
                head_oid.as_deref(),
                is_detached,
                is_unborn,
                use_color,
            ));
        }
        for (path, (x, y)) in by_path {
            if use_color {
                match (x, y) {
                    ('?', '?') => out.push_str(&format!("\x1b[31m??\x1b[m {}\n", path)),
                    ('U', 'U') => out.push_str(&format!("\x1b[31mUU\x1b[m {}\n", path)),
                    _ => {
                        if x != ' ' {
                            out.push_str(&format!("\x1b[32m{}\x1b[m", x));
                        } else {
                            out.push(' ');
                        }
                        if y != ' ' {
                            out.push_str(&format!("\x1b[31m{}\x1b[m", y));
                        } else {
                            out.push(' ');
                        }
                        out.push(' ');
                        out.push_str(&path);
                        out.push('\n');
                    }
                }
            } else {
                out.push(x);
                out.push(y);
                out.push(' ');
                out.push_str(&path);
                out.push('\n');
            }
        }
        return Ok(out);
    }

    let mut staged: Vec<(GitFileChangeStatus, String)> = Vec::new();
    let mut unstaged: Vec<(GitFileChangeStatus, String)> = Vec::new();
    let mut untracked_list: Vec<String> = Vec::new();

    for entry in statuses.iter() {
        let st = entry.status();
        if st.is_ignored() {
            continue;
        }
        let path = entry.path().ok().unwrap_or_default().to_string();
        if st.contains(Status::CONFLICTED) {
            unstaged.push((GitFileChangeStatus::Conflicted, path));
            continue;
        }
        if st.contains(Status::INDEX_NEW) {
            staged.push((GitFileChangeStatus::Added, path.clone()));
        } else if st.contains(Status::INDEX_RENAMED) {
            staged.push((GitFileChangeStatus::Renamed, path.clone()));
        } else if st.contains(Status::INDEX_DELETED) {
            staged.push((GitFileChangeStatus::Deleted, path.clone()));
        } else if st.contains(Status::INDEX_MODIFIED) || st.contains(Status::INDEX_TYPECHANGE) {
            staged.push((GitFileChangeStatus::Modified, path.clone()));
        }

        if st.contains(Status::WT_NEW) {
            untracked_list.push(path);
        } else if st.contains(Status::WT_RENAMED) {
            unstaged.push((GitFileChangeStatus::Renamed, path));
        } else if st.contains(Status::WT_DELETED) {
            unstaged.push((GitFileChangeStatus::Deleted, path));
        } else if st.contains(Status::WT_MODIFIED) || st.contains(Status::WT_TYPECHANGE) {
            unstaged.push((GitFileChangeStatus::Modified, path));
        }
    }

    let mut out = if is_detached {
        format!(
            "HEAD detached at {}\n",
            head_oid
                .as_deref()
                .map(|s| &s[..s.len().min(7)])
                .unwrap_or("unknown")
        )
    } else {
        format!("On branch {}\n", branch)
    };
    if is_rebase_state(repo.state()) {
        out = format!("rebase in progress\n{}", out);
    }
    if is_unborn {
        out.push_str("\nNo commits yet\n\n");
    }

    if staged.is_empty() && unstaged.is_empty() && untracked_list.is_empty() {
        out.push_str("nothing to commit, working tree clean\n");
        return Ok(out);
    }

    if !staged.is_empty() {
        out.push_str("Changes to be committed:\n");
        for (st, p) in staged {
            if use_color {
                out.push_str(&format!("\x1b[32m\t{:?}:   {}\x1b[m\n", st, p));
            } else {
                out.push_str(&format!("\t{:?}:   {}\n", st, p));
            }
        }
    }
    if !unstaged.is_empty() {
        out.push_str("Changes not staged for commit:\n");
        for (st, p) in unstaged {
            if use_color {
                out.push_str(&format!("\x1b[31m\t{:?}:   {}\x1b[m\n", st, p));
            } else {
                out.push_str(&format!("\t{:?}:   {}\n", st, p));
            }
        }
    }
    if !untracked_list.is_empty() {
        out.push_str("Untracked files:\n");
        for p in untracked_list {
            if use_color {
                out.push_str(&format!("\x1b[31m\t{}\x1b[m\n", p));
            } else {
                out.push_str(&format!("\t{}\n", p));
            }
        }
    }

    Ok(out)
}

fn format_branch_header_porcelain(
    repo: &Repository,
    branch: &str,
    head_oid: Option<&str>,
    is_detached: bool,
    is_unborn: bool,
    use_color: bool,
) -> String {
    if is_unborn {
        return if use_color {
            format!("## No commits yet on \x1b[32m{}\x1b[m\n", branch)
        } else {
            format!("## No commits yet on {}\n", branch)
        };
    }
    if is_detached {
        return if use_color {
            "## \x1b[31mHEAD (no branch)\x1b[m\n".to_string()
        } else {
            "## HEAD (no branch)\n".to_string()
        };
    }
    let mut line = if use_color {
        format!("## \x1b[32m{}\x1b[m", branch)
    } else {
        format!("## {}", branch)
    };
    if let Some((up_short, up_oid)) = resolve_upstream_ref(repo, branch) {
        if use_color {
            line.push_str(&format!("...\x1b[31m{}\x1b[m", up_short));
        } else {
            line.push_str(&format!("...{}", up_short));
        }
        if let Some(head_id) = head_oid.and_then(|s| Oid::from_str(s).ok()) {
            if let Ok((ahead, behind)) = repo.graph_ahead_behind(head_id, up_oid) {
                match (ahead, behind) {
                    (0, 0) => {}
                    (a, 0) => line.push_str(&format!(" [ahead {}]", a)),
                    (0, b) => line.push_str(&format!(" [behind {}]", b)),
                    (a, b) => line.push_str(&format!(" [ahead {}, behind {}]", a, b)),
                }
            }
        }
    }
    line.push('\n');
    line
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
    let mut all_tracked = false;
    let mut quiet = false;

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
            s if s.starts_with("--message=") => {
                message = s.strip_prefix("--message=").map(ToOwned::to_owned);
            }
            "--amend" => amend = true,
            "--allow-empty" => allow_empty = true,
            "--no-edit" | "--no-verify" => {}
            "-a" | "--all" => all_tracked = true,
            "-q" | "--quiet" => quiet = true,
            "-am" => {
                all_tracked = true;
                i += 1;
                let msg = args
                    .get(i)
                    .ok_or_else(|| "option `-m' requires a commit message".to_string())?;
                message = Some(msg.clone());
            }
            s if s.starts_with("-am") && s.len() > 3 => {
                all_tracked = true;
                message = s.strip_prefix("-am").map(ToOwned::to_owned);
            }
            s if s.starts_with("-m") => {
                message = s.strip_prefix("-m").map(ToOwned::to_owned);
            }
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            pos => {
                return Err(format!(
                    "error: pathspec '{}' is not supported by commit; stage files with git add or use -a",
                    pos
                ));
            }
        }
        i += 1;
    }

    let mut repo = ops::open_repo(cwd)?;
    let sig = default_signature(&repo, config_overrides)?;

    let is_merging = repo.state() == RepositoryState::Merge;
    let mut merge_oids: Vec<Oid> = Vec::new();
    if is_merging {
        repo.mergehead_foreach(|oid| {
            merge_oids.push(*oid);
            true
        })
        .map_err(|e| format!("failed to read MERGE_HEAD: {}", e))?;
    }

    let mut index = repo
        .index()
        .map_err(|e| format!("failed to open index: {}", e))?;
    if all_tracked {
        index
            .update_all(["*"].iter(), None)
            .map_err(|e| format!("failed to stage tracked changes: {}", e))?;
        index
            .write()
            .map_err(|e| format!("failed to write index: {}", e))?;
    }
    if index.has_conflicts() {
        return Err("error: Committing is not possible because you have unmerged files.".to_string());
    }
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
        if quiet {
            return Ok(String::new());
        }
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
            if !allow_empty && !is_merging && parent.tree_id() == tree.id() {
                return Err("nothing to commit, working tree clean".to_string());
            }
            parents.push(parent);
        }
        Err(e) if e.code() == ErrorCode::UnbornBranch => {
            if !allow_empty && !is_merging && index.is_empty() {
                return Err("nothing to commit".to_string());
            }
        }
        Err(e) => return Err(format!("failed to read HEAD: {}", e)),
    }

    for oid in merge_oids {
        let merge_parent = repo
            .find_commit(oid)
            .map_err(|e| format!("failed to resolve MERGE_HEAD commit {}: {}", oid, e))?;
        parents.push(merge_parent);
    }

    let parent_refs: Vec<&Commit> = parents.iter().collect();
    let oid = repo
        .commit(Some("HEAD"), &sig, &sig, &msg, &tree, &parent_refs)
        .map_err(|e| format!("failed to create commit: {}", e))?;

    if is_merging {
        repo.cleanup_state()
            .map_err(|e| format!("failed to clean merge state: {}", e))?;
    }

    if quiet {
        return Ok(String::new());
    }
    let branch = ops::head_info(&repo).0;
    let first_line = msg.lines().next().unwrap_or("");
    Ok(format!(
        "[{} {}] {}\n",
        branch,
        &oid.to_string()[..7],
        first_line
    ))
}

fn format_branch_with_template(
    repo: &Repository,
    branch: &git2::Branch<'_>,
    btype: BranchType,
    template: &str,
) -> String {
    let short_name = branch.name().ok().flatten().unwrap_or("");
    let full_name = branch.get().name().ok().unwrap_or(short_name);
    let oid_opt = branch
        .get()
        .target()
        .or_else(|| branch.get().peel_to_commit().ok().map(|c| c.id()));
    let oid_str = oid_opt.map(|o| o.to_string()).unwrap_or_default();
    let oid_short = &oid_str[..oid_str.len().min(7)];
    let subject = oid_opt
        .and_then(|id| repo.find_commit(id).ok())
        .and_then(|c| c.summary().ok().flatten().map(ToOwned::to_owned))
        .unwrap_or_default();

    let (up_short, up_full) = if btype == BranchType::Local {
        resolve_upstream_full_ref(repo, short_name)
            .map(|(full, short, _)| (short, full))
            .unwrap_or_default()
    } else {
        (String::new(), String::new())
    };

    let head_mark = if branch.is_head() { "*" } else { " " };

    template
        .replace("%(refname:short)", short_name)
        .replace("%(refname)", full_name)
        .replace("%(objectname:short)", oid_short)
        .replace("%(objectname)", &oid_str)
        .replace("%(upstream:short)", &up_short)
        .replace("%(upstream)", &up_full)
        .replace("%(HEAD)", head_mark)
        .replace("%(subject)", &subject)
}

fn cmd_branch(
    cwd: &Path,
    args: &[String],
    config_overrides: &HashMap<String, String>,
    opts: CliOptions,
) -> Result<(String, bool), String> {
    let mut show_all = false;
    let mut show_remote = false;
    let mut delete = false;
    let mut force_delete = false;
    let mut rename = false;
    let mut force_rename = false;
    let mut force = false;
    let mut verbose: u8 = 0;
    let mut show_current = false;
    let mut list_mode = false;
    let mut color_flag: Option<ColorWhen> = None;
    let mut format_str: Option<String> = None;
    let mut contains_rev: Option<String> = None;
    let mut merged_rev: Option<String> = None;
    let mut no_merged_rev: Option<String> = None;
    let mut set_upstream_to: Option<String> = None;
    let mut positional: Vec<String> = Vec::new();

    let mut i = 0;
    while i < args.len() {
        let arg = &args[i];
        match arg.as_str() {
            "-a" | "--all" => show_all = true,
            "-r" | "--remotes" => show_remote = true,
            "-d" | "--delete" => delete = true,
            "-D" => {
                delete = true;
                force_delete = true;
            }
            "-m" | "--move" => rename = true,
            "-M" => {
                rename = true;
                force_rename = true;
            }
            "-f" | "--force" => force = true,
            "-v" | "--verbose" => verbose = verbose.max(1),
            "-vv" => verbose = 2,
            "--show-current" => show_current = true,
            "-l" | "--list" => list_mode = true,
            "--format" => {
                i += 1;
                let val = args
                    .get(i)
                    .ok_or_else(|| "option `--format' requires a format string".to_string())?;
                format_str = Some(val.clone());
            }
            s if s.starts_with("--format=") => {
                format_str = Some(s.strip_prefix("--format=").unwrap_or("").to_string());
            }
            "--contains" => {
                i += 1;
                let val = args
                    .get(i)
                    .ok_or_else(|| "option `--contains' requires a revision".to_string())?;
                contains_rev = Some(val.clone());
            }
            s if s.starts_with("--contains=") => {
                contains_rev = Some(s.strip_prefix("--contains=").unwrap_or("").to_string());
            }
            "--merged" => {
                if let Some(next) = args.get(i + 1) {
                    if !next.starts_with('-') {
                        i += 1;
                        merged_rev = Some(next.clone());
                    } else {
                        merged_rev = Some("HEAD".to_string());
                    }
                } else {
                    merged_rev = Some("HEAD".to_string());
                }
            }
            s if s.starts_with("--merged=") => {
                merged_rev = Some(s.strip_prefix("--merged=").unwrap_or("").to_string());
            }
            "--no-merged" => {
                if let Some(next) = args.get(i + 1) {
                    if !next.starts_with('-') {
                        i += 1;
                        no_merged_rev = Some(next.clone());
                    } else {
                        no_merged_rev = Some("HEAD".to_string());
                    }
                } else {
                    no_merged_rev = Some("HEAD".to_string());
                }
            }
            s if s.starts_with("--no-merged=") => {
                no_merged_rev = Some(s.strip_prefix("--no-merged=").unwrap_or("").to_string());
            }
            "-u" | "--set-upstream-to" => {
                i += 1;
                let val = args
                    .get(i)
                    .ok_or_else(|| format!("option `{}' requires an upstream branch", arg))?;
                set_upstream_to = Some(val.clone());
            }
            s if s.starts_with("--set-upstream-to=") => {
                set_upstream_to =
                    Some(s.strip_prefix("--set-upstream-to=").unwrap_or("").to_string());
            }
            s if s.starts_with("-u") && s.len() > 2 => {
                set_upstream_to = Some(s.strip_prefix("-u").unwrap_or("").to_string());
            }
            s if parse_color_arg(s)?.is_some() => {
                color_flag = parse_color_arg(s)?;
            }
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            name => positional.push(name.to_string()),
        }
        i += 1;
    }

    let repo = ops::open_repo(cwd)?;

    if show_current {
        if repo.head_detached().unwrap_or(false) {
            return Ok((String::new(), false));
        }
        if let Ok(branch) = current_local_branch_name(&repo) {
            return Ok((format!("{}\n", branch), false));
        }
        return Ok((String::new(), false));
    }

    if let Some(upstream_name) = set_upstream_to {
        let local_name = match positional.first() {
            Some(n) => n.clone(),
            None => current_local_branch_name(&repo)?,
        };
        let mut branch = repo
            .find_branch(&local_name, BranchType::Local)
            .map_err(|e| format!("branch '{}' not found: {}", local_name, e))?;
        branch
            .set_upstream(Some(&upstream_name))
            .map_err(|e| format!("failed to set upstream '{}': {}", upstream_name, e))?;
        return Ok((
            format!("Branch '{}' set up to track '{}'.\n", local_name, upstream_name),
            false,
        ));
    }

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
        return Ok((format!("Deleted branch {}.\n", name), false));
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
        branch.rename(&new_name, force_rename).map_err(|e| {
            format!(
                "failed to rename branch '{}' to '{}': {}",
                old_name, new_name, e
            )
        })?;
        return Ok((String::new(), false));
    }

    let is_listing_query = list_mode
        || show_all
        || show_remote
        || verbose > 0
        || format_str.is_some()
        || contains_rev.is_some()
        || merged_rev.is_some()
        || no_merged_rev.is_some()
        || positional.is_empty();

    if !is_listing_query {
        let new_name = &positional[0];
        let commit = if let Some(start_point) = positional.get(1) {
            resolve_rev_single(&repo, start_point)?
                .peel_to_commit()
                .map_err(|e| format!("'{}' is not a valid commit: {}", start_point, e))?
        } else {
            repo.head()
                .and_then(|h| h.peel_to_commit())
                .map_err(|e| format!("cannot create branch without HEAD commit: {}", e))?
        };
        repo.branch(new_name, &commit, force)
            .map_err(|e| format!("failed to create branch '{}': {}", new_name, e))?;
        return Ok((String::new(), false));
    }

    let contains_oid = match contains_rev.as_deref() {
        Some(rev) => Some(
            resolve_rev_single(&repo, rev)?
                .peel_to_commit()
                .map_err(|e| format!("'{}' is not a valid commit: {}", rev, e))?
                .id(),
        ),
        None => None,
    };
    let merged_oid = match merged_rev.as_deref() {
        Some(rev) => Some(
            resolve_rev_single(&repo, rev)?
                .peel_to_commit()
                .map_err(|e| format!("'{}' is not a valid commit: {}", rev, e))?
                .id(),
        ),
        None => None,
    };
    let no_merged_oid = match no_merged_rev.as_deref() {
        Some(rev) => Some(
            resolve_rev_single(&repo, rev)?
                .peel_to_commit()
                .map_err(|e| format!("'{}' is not a valid commit: {}", rev, e))?
                .id(),
        ),
        None => None,
    };

    let filter = if show_all {
        None
    } else if show_remote {
        Some(BranchType::Remote)
    } else {
        Some(BranchType::Local)
    };

    let pattern_spec = if !positional.is_empty() {
        Some(
            Pathspec::new(positional.iter().map(String::as_str))
                .map_err(|e| format!("invalid branch pattern: {}", e))?,
        )
    } else {
        None
    };

    let use_color = format_str.is_none()
        && resolve_color(Some(&repo), config_overrides, "branch", color_flag, opts);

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
        if name.ends_with("/HEAD") {
            continue;
        }
        if let Some(ref ps) = pattern_spec {
            if !ps.matches_path(Path::new(name), PathspecFlags::DEFAULT) {
                continue;
            }
        }

        let branch_oid = branch
            .get()
            .peel_to_commit()
            .ok()
            .map(|c| c.id())
            .or_else(|| branch.get().target());

        if let Some(target_id) = contains_oid {
            let Some(bid) = branch_oid else { continue };
            if bid != target_id && !repo.graph_descendant_of(bid, target_id).unwrap_or(false) {
                continue;
            }
        }
        if let Some(target_id) = merged_oid {
            let Some(bid) = branch_oid else { continue };
            if bid != target_id && !repo.graph_descendant_of(target_id, bid).unwrap_or(false) {
                continue;
            }
        }
        if let Some(target_id) = no_merged_oid {
            let Some(bid) = branch_oid else { continue };
            if bid == target_id || repo.graph_descendant_of(target_id, bid).unwrap_or(false) {
                continue;
            }
        }

        if let Some(ref fmt) = format_str {
            out.push_str(&format_branch_with_template(&repo, &branch, btype, fmt));
            out.push('\n');
            continue;
        }

        let prefix = if branch.is_head() { "* " } else { "  " };
        let display_name = if btype == BranchType::Remote && !show_remote {
            format!("remotes/{}", name)
        } else {
            name.to_string()
        };
        let rendered_name = if use_color {
            if branch.is_head() {
                format!("\x1b[32m{}\x1b[m", display_name)
            } else if btype == BranchType::Remote {
                format!("\x1b[31m{}\x1b[m", display_name)
            } else {
                display_name
            }
        } else {
            display_name
        };

        if verbose > 0 {
            let short_id = branch_oid
                .map(|id| {
                    let s = id.to_string();
                    s[..7.min(s.len())].to_string()
                })
                .unwrap_or_else(|| "0000000".to_string());
            let subject = branch_oid
                .and_then(|id| repo.find_commit(id).ok())
                .and_then(|c| c.summary().ok().flatten().map(ToOwned::to_owned))
                .unwrap_or_default();
            let track_info = if verbose >= 2 && btype == BranchType::Local {
                if let (Some(bid), Some((up_short, up_oid))) =
                    (branch_oid, resolve_upstream_ref(&repo, name))
                {
                    let up_display = if use_color {
                        format!("\x1b[34m{}\x1b[m", up_short)
                    } else {
                        up_short
                    };
                    match repo.graph_ahead_behind(bid, up_oid) {
                        Ok((0, 0)) => format!("[{}] ", up_display),
                        Ok((a, 0)) => format!("[{}: ahead {}] ", up_display, a),
                        Ok((0, b)) => format!("[{}: behind {}] ", up_display, b),
                        Ok((a, b)) => format!("[{}: ahead {}, behind {}] ", up_display, a, b),
                        Err(_) => format!("[{}] ", up_display),
                    }
                } else {
                    String::new()
                }
            } else {
                String::new()
            };
            out.push_str(&format!(
                "{}{} {} {}{}\n",
                prefix, rendered_name, short_id, track_info, subject
            ));
        } else {
            out.push_str(&format!("{}{}\n", prefix, rendered_name));
        }
    }
    Ok((out, true))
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

pub(crate) fn canonicalize_longest_existing_prefix(path: &Path) -> PathBuf {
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

pub(crate) fn normalize_repo_pathspec(repo: &Repository, cwd: &Path, raw: &str) -> Result<String, String> {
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

pub(crate) fn normalize_pathspecs(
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
    let obj = resolve_rev_single(repo, tree_spec)?;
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
                || resolve_rev_single(&repo, arg)
                    .and_then(|o| o.peel_to_commit().map_err(|e| e.to_string()))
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
            let is_treeish = resolve_rev_single(&repo, first)
                .and_then(|o| o.peel_to_tree().map_err(|e| e.to_string()))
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
            Some(sp) => resolve_rev_single(&repo, sp)?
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

    let obj = resolve_rev_single(&repo, target).map_err(|e| {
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
            let obj = resolve_rev_single(repo, src)?;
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
    let mut fetch_all = false;
    let mut prune = false;
    let mut download_tags = false;
    let mut quiet = false;
    let mut saw_dd = false;
    let mut positional: Vec<String> = Vec::new();

    for arg in args {
        if saw_dd {
            positional.push(arg.clone());
            continue;
        }
        match arg.as_str() {
            "--" => saw_dd = true,
            "--all" => fetch_all = true,
            "-p" | "--prune" => prune = true,
            "--tags" => download_tags = true,
            "-q" | "--quiet" => quiet = true,
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            p => positional.push(p.to_string()),
        }
    }
    let _ = quiet;

    let repo = ops::open_repo(cwd)?;
    let make_opts = || {
        let mut opts = remote::make_fetch_options(auth);
        if prune {
            opts.prune(FetchPrune::On);
        }
        if download_tags {
            opts.download_tags(AutotagOption::All);
        }
        opts
    };

    if fetch_all {
        let remotes = repo
            .remotes()
            .map_err(|e| format!("failed to list remotes: {}", e))?;
        for remote_name in remotes.iter().flatten().flatten() {
            let _ = ensure_safe_repo_origin_url(&repo, remote_name, auth)?;
            let mut remote = repo
                .find_remote(remote_name)
                .map_err(|e| format!("failed to find remote '{}': {}", remote_name, e))?;
            let mut opts = make_opts();
            remote
                .fetch(&[] as &[&str], Some(&mut opts), None)
                .map_err(|e| format!("fetch from '{}' failed: {}", remote_name, e))?;
        }
        return Ok(String::new());
    }

    let remote_name = positional.first().map(String::as_str).unwrap_or("origin");
    let refspecs: Vec<&str> = positional.iter().skip(1).map(String::as_str).collect();

    let _ = ensure_safe_repo_origin_url(&repo, remote_name, auth)?;
    let mut remote = repo
        .find_remote(remote_name)
        .map_err(|e| format!("failed to find remote '{}': {}", remote_name, e))?;
    let mut opts = make_opts();
    remote
        .fetch(&refspecs, Some(&mut opts), None)
        .map_err(|e| format!("fetch from '{}' failed: {}", remote_name, e))?;
    Ok(String::new())
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum MergeFastForwardMode {
    Default,
    FastForwardOnly,
    NoFastForward,
}

fn merge_annotated_commit(
    repo: &Repository,
    target_commit: &AnnotatedCommit<'_>,
    merge_msg: &str,
    ff_mode: MergeFastForwardMode,
    quiet: bool,
    config_overrides: &HashMap<String, String>,
) -> Result<String, String> {
    let (analysis, _) = repo
        .merge_analysis(&[target_commit])
        .map_err(|e| format!("merge analysis failed: {}", e))?;

    if analysis.is_up_to_date() {
        return Ok(if quiet {
            String::new()
        } else {
            "Already up to date.\n".to_string()
        });
    }

    let (current_branch, _, is_detached) = ops::head_info(repo);

    if (analysis.is_fast_forward() || analysis.is_unborn())
        && ff_mode != MergeFastForwardMode::NoFastForward
    {
        let commit = repo
            .find_commit(target_commit.id())
            .map_err(|e| format!("failed to find target commit: {}", e))?;
        repo.checkout_tree(
            commit.as_object(),
            Some(&mut git2::build::CheckoutBuilder::default().safe()),
        )
        .map_err(|e| format!("failed to checkout fast-forward: {}", e))?;

        if is_detached {
            repo.set_head_detached(commit.id())
                .map_err(|e| format!("failed to update HEAD: {}", e))?;
        } else {
            let refname = format!("refs/heads/{}", current_branch);
            if let Ok(mut reference) = repo.find_reference(&refname) {
                reference
                    .set_target(target_commit.id(), "merge: fast-forward")
                    .map_err(|e| format!("failed to update '{}': {}", refname, e))?;
            } else {
                repo.reference(&refname, target_commit.id(), true, "merge: unborn")
                    .map_err(|e| format!("failed to create '{}': {}", refname, e))?;
            }
            repo.set_head(&refname)
                .map_err(|e| format!("failed to set HEAD: {}", e))?;
        }
        return Ok(if quiet {
            String::new()
        } else {
            format!(
                "Updating to {}\nFast-forward\n",
                &target_commit.id().to_string()[..7]
            )
        });
    }

    if ff_mode == MergeFastForwardMode::FastForwardOnly {
        return Err("fatal: Not possible to fast-forward, aborting.".to_string());
    }

    if analysis.is_normal() || (analysis.is_fast_forward() && ff_mode == MergeFastForwardMode::NoFastForward) {
        let head_commit = repo
            .head()
            .and_then(|h| h.peel_to_commit())
            .map_err(|e| format!("failed to resolve HEAD commit: {}", e))?;
        let target_obj = repo
            .find_commit(target_commit.id())
            .map_err(|e| format!("failed to find target commit: {}", e))?;
        repo.merge(&[target_commit], None, None)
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
        let sig = default_signature(repo, config_overrides)?;
        repo.commit(
            Some("HEAD"),
            &sig,
            &sig,
            merge_msg,
            &tree,
            &[&head_commit, &target_obj],
        )
        .map_err(|e| format!("failed to commit merge: {}", e))?;
        repo.cleanup_state()
            .map_err(|e| format!("failed to clean merge state: {}", e))?;
        return Ok(if quiet {
            String::new()
        } else {
            "Merge made by the 'ort' strategy.\n".to_string()
        });
    }

    Err("merge failed: unsupported merge analysis state".to_string())
}

fn is_rebase_state(state: RepositoryState) -> bool {
    matches!(
        state,
        RepositoryState::Rebase
            | RepositoryState::RebaseInteractive
            | RepositoryState::RebaseMerge
    )
}

fn parse_git_bool(raw: &str) -> Option<bool> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "true" | "1" | "yes" | "on" => Some(true),
        "false" | "0" | "no" | "off" => Some(false),
        _ => None,
    }
}

fn parse_pull_rebase_value(raw: &str, key: &str) -> Result<bool, String> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "true" | "1" | "yes" | "on" | "merges" => Ok(true),
        "false" | "0" | "no" | "off" => Ok(false),
        "interactive" => Err(format!("error: '{}=interactive' is not supported", key)),
        other => Err(format!("error: invalid value '{}' for '{}'", other, key)),
    }
}

fn resolve_pull_rebase(
    repo: &Repository,
    current_branch: &str,
    config_overrides: &HashMap<String, String>,
    cli_flag: Option<bool>,
) -> Result<bool, String> {
    if let Some(val) = cli_flag {
        return Ok(val);
    }
    let branch_key = format!("branch.{}.rebase", current_branch);
    if let Some(raw) = config_overrides.get(&branch_key.to_ascii_lowercase()) {
        return parse_pull_rebase_value(raw, &branch_key);
    }
    let cfg = repo.config().ok();
    if let Some(c) = cfg.as_ref() {
        if let Ok(raw) = c.get_string(&branch_key) {
            return parse_pull_rebase_value(&raw, &branch_key);
        }
        if let Ok(val) = c.get_bool(&branch_key) {
            return Ok(val);
        }
    }
    if let Some(raw) = config_overrides.get("pull.rebase") {
        return parse_pull_rebase_value(raw, "pull.rebase");
    }
    if let Some(c) = cfg.as_ref() {
        if let Ok(raw) = c.get_string("pull.rebase") {
            return parse_pull_rebase_value(&raw, "pull.rebase");
        }
        if let Ok(val) = c.get_bool("pull.rebase") {
            return Ok(val);
        }
    }
    Ok(false)
}

fn resolve_rebase_autostash(
    repo: &Repository,
    config_overrides: &HashMap<String, String>,
    cli_flag: Option<bool>,
) -> bool {
    if let Some(val) = cli_flag {
        return val;
    }
    if let Some(val) = config_overrides
        .get("rebase.autostash")
        .and_then(|v| parse_git_bool(v))
    {
        return val;
    }
    if let Ok(cfg) = repo.config() {
        if let Ok(val) = cfg.get_bool("rebase.autostash") {
            return val;
        }
        if let Ok(raw) = cfg.get_string("rebase.autostash") {
            if let Some(val) = parse_git_bool(&raw) {
                return val;
            }
        }
    }
    false
}

fn has_dirty_tracked_changes(repo: &Repository) -> Result<bool, String> {
    let mut opts = StatusOptions::new();
    opts.include_untracked(false).include_ignored(false);
    let statuses = repo
        .statuses(Some(&mut opts))
        .map_err(|e| format!("failed to check repository status: {}", e))?;
    Ok(!statuses.is_empty())
}

fn collect_conflicted_paths(index: &git2::Index) -> Vec<String> {
    let mut paths = BTreeSet::new();
    if let Ok(conflicts) = index.conflicts() {
        for conflict in conflicts.flatten() {
            if let Some(entry) = conflict.our.or(conflict.their).or(conflict.ancestor) {
                let p = String::from_utf8_lossy(&entry.path).to_string();
                if !p.is_empty() {
                    paths.insert(p);
                }
            }
        }
    }
    paths.into_iter().collect()
}

fn rebase_head_ref_display(repo: &Repository) -> String {
    if repo.head_detached().unwrap_or(false) {
        return "HEAD".to_string();
    }
    repo.head()
        .ok()
        .and_then(|h| h.name().ok().map(ToOwned::to_owned))
        .unwrap_or_else(|| "HEAD".to_string())
}

fn find_stash_index_by_oid(repo: &mut Repository, target: Oid) -> Option<usize> {
    let mut found = None;
    let _ = repo.stash_foreach(|index, _name, oid| {
        if *oid == target {
            found = Some(index);
            false
        } else {
            true
        }
    });
    found
}

fn format_stash_ref(repo: &mut Repository, target: Oid) -> String {
    match find_stash_index_by_oid(repo, target) {
        Some(idx) => format!("stash@{{{}}}", idx),
        None => target.to_string(),
    }
}

fn pop_autostash_by_oid(repo: &mut Repository, target: Oid) -> Result<(), String> {
    let Some(idx) = find_stash_index_by_oid(repo, target) else {
        return Err(format!(
            "autostash commit {} was not found in refs/stash",
            target
        ));
    };
    if let Err(e) = repo.stash_apply(idx, None) {
        return Err(format!(
            "applying autostash failed ({}); your autostashed changes remain in stash@{{{}}}",
            e, idx
        ));
    }
    let has_conflicts = repo
        .index()
        .map(|index| index.has_conflicts())
        .unwrap_or(false);
    if has_conflicts {
        return Err(format!(
            "applying autostash caused merge conflicts; your autostashed changes remain in stash@{{{}}}",
            idx
        ));
    }
    repo.stash_drop(idx).map_err(|e| {
        format!(
            "applied autostash, but failed to drop stash@{{{}}} ({})",
            idx, e
        )
    })
}

fn rebase_state_dir(repo: &Repository) -> PathBuf {
    let merge_dir = repo.path().join("rebase-merge");
    if merge_dir.is_dir() {
        return merge_dir;
    }
    let apply_dir = repo.path().join("rebase-apply");
    if apply_dir.is_dir() {
        return apply_dir;
    }
    merge_dir
}

fn persist_rebase_autostash(repo: &Repository, oid: Oid) -> Result<(), String> {
    let path = rebase_state_dir(repo).join("autostash");
    std::fs::write(&path, format!("{}\n", oid))
        .map_err(|e| format!("failed to persist rebase autostash '{}': {}", path.display(), e))
}

fn read_rebase_autostash(repo: &Repository) -> Option<Oid> {
    for dir in ["rebase-merge", "rebase-apply"] {
        let path = repo.path().join(dir).join("autostash");
        if let Ok(raw) = std::fs::read_to_string(&path) {
            if let Ok(oid) = Oid::from_str(raw.trim()) {
                return Some(oid);
            }
        }
    }
    None
}

fn remove_workdir_paths_absent_from_tree(
    repo: &Repository,
    head_tree: &git2::Tree<'_>,
    index: &git2::Index,
) -> Result<(), String> {
    let workdir = repo
        .workdir()
        .ok_or_else(|| "cannot skip rebase in bare repository".to_string())?;
    let canon_workdir = canonicalize_longest_existing_prefix(workdir);

    let mut index_paths = BTreeSet::new();
    for entry in index.iter() {
        let p = String::from_utf8_lossy(&entry.path).to_string();
        if !p.is_empty() {
            index_paths.insert(p);
        }
    }
    for p in collect_conflicted_paths(index) {
        index_paths.insert(p);
    }

    for rel in index_paths {
        let rel_path = Path::new(&rel);
        if head_tree.get_path(rel_path).is_ok() {
            continue;
        }
        if rel_path
            .components()
            .any(|c| matches!(c, Component::ParentDir | Component::RootDir | Component::Prefix(_)))
        {
            continue;
        }
        let abs = workdir.join(rel_path);
        let canon_parent = abs
            .parent()
            .map(canonicalize_longest_existing_prefix)
            .unwrap_or_else(|| canon_workdir.clone());
        if !canon_parent.starts_with(&canon_workdir) {
            continue;
        }

        match std::fs::symlink_metadata(&abs) {
            Ok(meta) => {
                if meta.file_type().is_symlink() || !meta.is_dir() {
                    std::fs::remove_file(&abs)
                        .map_err(|e| format!("failed to remove file '{}': {}", rel, e))?;
                } else {
                    std::fs::remove_dir_all(&abs)
                        .map_err(|e| format!("failed to remove directory '{}': {}", rel, e))?;
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => {
                return Err(format!("failed to inspect '{}': {}", rel, e));
            }
        }
    }
    Ok(())
}

#[derive(Clone, Debug)]
enum RebaseTarget {
    Ref(String),
    Commit(Oid),
}

impl RebaseTarget {
    fn to_annotated<'repo>(
        &self,
        repo: &'repo Repository,
    ) -> Result<AnnotatedCommit<'repo>, String> {
        match self {
            RebaseTarget::Ref(refname) => {
                let reference = repo
                    .find_reference(refname)
                    .map_err(|e| format!("failed to find reference '{}': {}", refname, e))?;
                repo.reference_to_annotated_commit(&reference)
                    .map_err(|e| format!("failed to resolve reference '{}': {}", refname, e))
            }
            RebaseTarget::Commit(oid) => repo
                .find_annotated_commit(*oid)
                .map_err(|e| format!("failed to resolve commit {}: {}", oid, e)),
        }
    }
}

fn resolve_rebase_target(
    repo: &Repository,
    spec: &str,
    local_branch_only_ref: bool,
) -> Result<RebaseTarget, String> {
    if local_branch_only_ref {
        let branch_name = spec.strip_prefix("refs/heads/").unwrap_or(spec);
        if let Ok(branch) = repo.find_branch(branch_name, BranchType::Local) {
            if let Ok(name) = branch.get().name() {
                return Ok(RebaseTarget::Ref(name.to_string()));
            }
        }
    } else if let Ok(reference) = repo.resolve_reference_from_short_name(spec) {
        if let Ok(name) = reference.name() {
            if name.starts_with("refs/") {
                if let Ok(commit) = reference.peel_to_commit() {
                    if resolve_rev_single(repo, spec)
                        .ok()
                        .and_then(|o| o.peel_to_commit().ok())
                        .map(|c| c.id())
                        == Some(commit.id())
                    {
                        return Ok(RebaseTarget::Ref(name.to_string()));
                    }
                }
            }
        }
    }

    let commit = resolve_rev_single(repo, spec)?
        .peel_to_commit()
        .map_err(|e| format!("fatal: '{}' is not a commit: {}", spec, e))?;
    Ok(RebaseTarget::Commit(commit.id()))
}

fn continue_or_step_rebase(
    repo: &Repository,
    rebase: &mut Rebase<'_>,
    committer: &Signature<'_>,
) -> Result<(), String> {
    while let Some(op_res) = rebase.next() {
        let _op = op_res.map_err(|e| format!("rebase failed: {}", e))?;
        let index = repo
            .index()
            .map_err(|e| format!("failed to open index during rebase: {}", e))?;
        if index.has_conflicts() {
            let conflicted = collect_conflicted_paths(&index);
            let mut msg = String::from("CONFLICT (content): Merge conflict");
            if !conflicted.is_empty() {
                msg.push_str(" in: ");
                msg.push_str(&conflicted.join(", "));
            }
            msg.push_str(
                "\nerror: could not apply commit cleanly.\n\
                 Resolve all conflicts manually, mark them as resolved with\n  \
                 git add <pathspec>...\n\
                 and run \"git rebase --continue\".\n\
                 Alternatively, skip this commit with \"git rebase --skip\", or abort with \"git rebase --abort\".",
            );
            return Err(msg);
        }

        match rebase.commit(None, committer, None) {
            Ok(_) => {}
            Err(e) if e.code() == ErrorCode::Applied => {}
            Err(e) => {
                return Err(format!("failed to commit rebased patch: {}", e));
            }
        }
    }

    rebase
        .finish(Some(committer))
        .map_err(|e| format!("failed to finish rebase: {}", e))?;
    Ok(())
}

enum RebaseOutcome {
    UpToDate(String),
    FastForward(String),
    Rebased,
}

fn finish_rebase_with_autostash(
    repo: &mut Repository,
    step_res: Result<RebaseOutcome, String>,
    autostash_oid: Option<Oid>,
    quiet: bool,
) -> Result<String, String> {
    match step_res {
        Err(err) => {
            if let Some(oid) = autostash_oid {
                if repo.state() == RepositoryState::Clean {
                    if let Err(pop_err) = pop_autostash_by_oid(repo, oid) {
                        return Err(format!(
                            "{}\nAdditionally, restoring autostash failed: {}",
                            err, pop_err
                        ));
                    }
                    return Err(err);
                }
                let stash_ref = format_stash_ref(repo, oid);
                return Err(format!(
                    "{}\nnote: Your local changes were autostashed in {}.",
                    err, stash_ref
                ));
            }
            Err(err)
        }
        Ok(outcome) => {
            let head_display = rebase_head_ref_display(repo);
            if let Some(oid) = autostash_oid {
                if let Err(pop_err) = pop_autostash_by_oid(repo, oid) {
                    let prefix = match &outcome {
                        RebaseOutcome::UpToDate(msg) if !msg.is_empty() => {
                            msg.trim_end().to_string()
                        }
                        RebaseOutcome::UpToDate(_) => {
                            format!("{} is up to date.", head_display)
                        }
                        RebaseOutcome::FastForward(msg) if !msg.is_empty() => {
                            msg.trim_end().to_string()
                        }
                        RebaseOutcome::FastForward(_) => {
                            format!("Fast-forwarded {}.", head_display)
                        }
                        RebaseOutcome::Rebased => {
                            format!("Successfully rebased and updated {}.", head_display)
                        }
                    };
                    return Err(format!(
                        "{}\nerror: {} Resolve conflicts or run 'git stash pop'.",
                        prefix, pop_err
                    ));
                }
            }

            Ok(match outcome {
                RebaseOutcome::UpToDate(msg) | RebaseOutcome::FastForward(msg) => msg,
                RebaseOutcome::Rebased => {
                    if quiet {
                        String::new()
                    } else {
                        format!("Successfully rebased and updated {}.\n", head_display)
                    }
                }
            })
        }
    }
}

fn rebase_branch_onto(
    repo: &mut Repository,
    branch_target: Option<&RebaseTarget>,
    upstream_target: &RebaseTarget,
    onto_target: Option<&RebaseTarget>,
    autostash: bool,
    quiet: bool,
    config_overrides: &HashMap<String, String>,
) -> Result<String, String> {
    if repo.state() != RepositoryState::Clean {
        return Err(
            "error: cannot rebase: repository is not in a clean state (another operation is in progress)."
                .to_string(),
        );
    }

    let committer = default_signature(repo, config_overrides)?;

    let mut autostash_oid: Option<Oid> = None;
    if has_dirty_tracked_changes(repo)? {
        if !autostash {
            return Err(
                "error: cannot rebase: You have unstaged or uncommitted changes.\nPlease commit or stash them."
                    .to_string(),
            );
        }
        let oid = repo
            .stash_save(&committer, "autostash", Some(StashFlags::DEFAULT))
            .map_err(|e| format!("failed to autostash local changes: {}", e))?;
        autostash_oid = Some(oid);
    }

    let step_res: Result<RebaseOutcome, String> = (|| {
        let upstream_ac = upstream_target.to_annotated(repo)?;
        let onto_ac = match onto_target {
            Some(t) => Some(t.to_annotated(repo)?),
            None => None,
        };
        let branch_ac = match branch_target {
            Some(t) => Some(t.to_annotated(repo)?),
            None => None,
        };

        if onto_ac.is_none() && branch_ac.is_none() {
            let (analysis, _) = repo
                .merge_analysis(&[&upstream_ac])
                .map_err(|e| format!("rebase analysis failed: {}", e))?;
            let (current_branch, _, is_detached) = ops::head_info(repo);

            if analysis.is_up_to_date() {
                let msg = if quiet {
                    String::new()
                } else if is_detached {
                    "HEAD is up to date.\n".to_string()
                } else {
                    format!("Current branch {} is up to date.\n", current_branch)
                };
                return Ok(RebaseOutcome::UpToDate(msg));
            }

            if analysis.is_fast_forward() || analysis.is_unborn() {
                let commit = repo
                    .find_commit(upstream_ac.id())
                    .map_err(|e| format!("failed to find upstream commit: {}", e))?;
                repo.checkout_tree(
                    commit.as_object(),
                    Some(&mut CheckoutBuilder::default().safe()),
                )
                .map_err(|e| format!("failed to checkout fast-forward: {}", e))?;

                if is_detached {
                    repo.set_head_detached(commit.id())
                        .map_err(|e| format!("failed to update HEAD: {}", e))?;
                } else {
                    let refname = format!("refs/heads/{}", current_branch);
                    if let Ok(mut reference) = repo.find_reference(&refname) {
                        reference
                            .set_target(upstream_ac.id(), "rebase: fast-forward")
                            .map_err(|e| format!("failed to update '{}': {}", refname, e))?;
                    } else {
                        repo.reference(&refname, upstream_ac.id(), true, "rebase: unborn")
                            .map_err(|e| format!("failed to create '{}': {}", refname, e))?;
                    }
                    repo.set_head(&refname)
                        .map_err(|e| format!("failed to set HEAD: {}", e))?;
                }

                let msg = if quiet {
                    String::new()
                } else {
                    format!(
                        "Fast-forwarded {} to {}.\n",
                        current_branch,
                        &upstream_ac.id().to_string()[..7]
                    )
                };
                return Ok(RebaseOutcome::FastForward(msg));
            }
        }

        let mut rebase_opts = RebaseOptions::new();
        rebase_opts.quiet(quiet);
        let mut rebase = repo
            .rebase(
                branch_ac.as_ref(),
                Some(&upstream_ac),
                onto_ac.as_ref(),
                Some(&mut rebase_opts),
            )
            .map_err(|e| format!("rebase failed: {}", e))?;
        if let Some(oid) = autostash_oid {
            persist_rebase_autostash(repo, oid)?;
        }
        continue_or_step_rebase(repo, &mut rebase, &committer)?;
        Ok(RebaseOutcome::Rebased)
    })();

    finish_rebase_with_autostash(repo, step_res, autostash_oid, quiet)
}

fn cmd_rebase(
    cwd: &Path,
    args: &[String],
    config_overrides: &HashMap<String, String>,
) -> Result<String, String> {
    let mut do_continue = false;
    let mut do_abort = false;
    let mut do_skip = false;
    let mut onto_spec: Option<String> = None;
    let mut autostash_cli: Option<bool> = None;
    let mut quiet = false;
    let mut saw_dd = false;
    let mut positional: Vec<String> = Vec::new();

    let mut i = 0;
    while i < args.len() {
        let arg = &args[i];
        if saw_dd {
            positional.push(arg.clone());
            i += 1;
            continue;
        }
        match arg.as_str() {
            "--" => saw_dd = true,
            "--continue" => do_continue = true,
            "--abort" => do_abort = true,
            "--skip" => do_skip = true,
            "--autostash" => autostash_cli = Some(true),
            "--no-autostash" => autostash_cli = Some(false),
            "-q" | "--quiet" => quiet = true,
            "-i" | "--interactive" => {
                return Err(
                    "error: interactive rebase ('-i') is not supported; use non-interactive 'git rebase <upstream>'"
                        .to_string(),
                );
            }
            "--onto" => {
                i += 1;
                let val = args
                    .get(i)
                    .ok_or_else(|| "option `--onto' requires a value".to_string())?;
                if val.is_empty() {
                    return Err("option `--onto' requires a non-empty value".to_string());
                }
                onto_spec = Some(val.clone());
            }
            s if s.starts_with("--onto=") => {
                let val = s.strip_prefix("--onto=").unwrap_or("");
                if val.is_empty() {
                    return Err("option `--onto' requires a non-empty value".to_string());
                }
                onto_spec = Some(val.to_string());
            }
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            p => positional.push(p.to_string()),
        }
        i += 1;
    }

    let action_count = usize::from(do_continue) + usize::from(do_abort) + usize::from(do_skip);
    if action_count > 1 {
        return Err("error: --continue, --abort, and --skip are mutually exclusive".to_string());
    }
    if action_count == 1 && (!positional.is_empty() || onto_spec.is_some()) {
        return Err(
            "error: --continue, --abort, and --skip cannot be combined with positional arguments or --onto"
                .to_string(),
        );
    }

    let mut repo = ops::open_repo(cwd)?;

    if do_abort {
        if !is_rebase_state(repo.state()) {
            return Err("fatal: No rebase in progress?".to_string());
        }
        let autostash_oid = read_rebase_autostash(&repo);
        {
            let mut rebase = repo
                .open_rebase(None)
                .map_err(|e| format!("failed to open rebase: {}", e))?;
            rebase
                .abort()
                .map_err(|e| format!("rebase --abort failed: {}", e))?;
        }
        if let Some(oid) = autostash_oid {
            if let Err(pop_err) = pop_autostash_by_oid(&mut repo, oid) {
                return Err(format!(
                    "Rebase aborted, but {}. Resolve conflicts or run 'git stash pop'.",
                    pop_err
                ));
            }
        }
        return Ok(String::new());
    }

    if do_continue {
        if !is_rebase_state(repo.state()) {
            return Err("fatal: No rebase in progress?".to_string());
        }
        if repo
            .index()
            .map_err(|e| format!("failed to open index: {}", e))?
            .has_conflicts()
        {
            return Err(
                "error: Fix all conflicts manually, mark them as resolved with 'git add', then run 'git rebase --continue'."
                    .to_string(),
            );
        }
        let autostash_oid = read_rebase_autostash(&repo);
        let committer = default_signature(&repo, config_overrides)?;
        let step_res: Result<RebaseOutcome, String> = (|| {
            let mut rebase = repo
                .open_rebase(None)
                .map_err(|e| format!("failed to open rebase: {}", e))?;
            if rebase.operation_current().is_some() {
                match rebase.commit(None, &committer, None) {
                    Ok(_) => {}
                    Err(e) if e.code() == ErrorCode::Applied => {}
                    Err(e) if e.code() == ErrorCode::Unmerged => {
                        return Err(
                            "error: Fix all conflicts manually, mark them as resolved with 'git add', then run 'git rebase --continue'."
                                .to_string(),
                        );
                    }
                    Err(e) => return Err(format!("failed to commit rebased patch: {}", e)),
                }
            }
            continue_or_step_rebase(&repo, &mut rebase, &committer)?;
            Ok(RebaseOutcome::Rebased)
        })();
        return finish_rebase_with_autostash(&mut repo, step_res, autostash_oid, quiet);
    }

    if do_skip {
        if !is_rebase_state(repo.state()) {
            return Err("fatal: No rebase in progress?".to_string());
        }
        let autostash_oid = read_rebase_autostash(&repo);
        let committer = default_signature(&repo, config_overrides)?;
        let step_res: Result<RebaseOutcome, String> = (|| {
            let mut rebase = repo
                .open_rebase(None)
                .map_err(|e| format!("failed to open rebase: {}", e))?;
            let head_tree = repo
                .head()
                .and_then(|h| h.peel_to_tree())
                .map_err(|e| format!("failed to resolve HEAD tree: {}", e))?;
            {
                let mut index = repo
                    .index()
                    .map_err(|e| format!("failed to open index: {}", e))?;
                remove_workdir_paths_absent_from_tree(&repo, &head_tree, &index)?;
                index
                    .read_tree(&head_tree)
                    .map_err(|e| format!("failed to reset index to HEAD tree: {}", e))?;
                index
                    .write()
                    .map_err(|e| format!("failed to write index: {}", e))?;
            }
            let mut cb = CheckoutBuilder::default();
            cb.force();
            repo.checkout_head(Some(&mut cb))
                .map_err(|e| format!("failed to reset working tree for rebase --skip: {}", e))?;

            continue_or_step_rebase(&repo, &mut rebase, &committer)?;
            Ok(RebaseOutcome::Rebased)
        })();
        return finish_rebase_with_autostash(&mut repo, step_res, autostash_oid, quiet);
    }

    if positional.len() > 2 {
        return Err(format!(
            "error: unexpected positional argument '{}'",
            positional[2]
        ));
    }

    let upstream_target = match positional.first() {
        Some(spec) => resolve_rebase_target(&repo, spec, false)?,
        None => {
            let cur = current_local_branch_name(&repo)?;
            let (full_ref, _, _) = resolve_upstream_full_ref(&repo, &cur).ok_or_else(|| {
                format!(
                    "fatal: no upstream configured for branch '{}'; specify <upstream>",
                    cur
                )
            })?;
            RebaseTarget::Ref(full_ref)
        }
    };

    let onto_target = match onto_spec.as_deref() {
        Some(spec) => Some(resolve_rebase_target(&repo, spec, false)?),
        None => None,
    };

    let branch_target = match positional.get(1).map(String::as_str) {
        Some("HEAD") | Some("@") | None => None,
        Some(spec) => Some(resolve_rebase_target(&repo, spec, true)?),
    };

    let autostash = resolve_rebase_autostash(&repo, config_overrides, autostash_cli);
    rebase_branch_onto(
        &mut repo,
        branch_target.as_ref(),
        &upstream_target,
        onto_target.as_ref(),
        autostash,
        quiet,
        config_overrides,
    )
}

fn cmd_pull(
    cwd: &Path,
    args: &[String],
    auth: &AuthConfig,
    config_overrides: &HashMap<String, String>,
) -> Result<String, String> {
    let mut ff_mode = MergeFastForwardMode::Default;
    let mut rebase_cli: Option<bool> = None;
    let mut autostash_cli: Option<bool> = None;
    let mut quiet = false;
    let mut positional: Vec<String> = Vec::new();

    for arg in args {
        match arg.as_str() {
            "--ff-only" => ff_mode = MergeFastForwardMode::FastForwardOnly,
            "--no-ff" => ff_mode = MergeFastForwardMode::NoFastForward,
            "--ff" => ff_mode = MergeFastForwardMode::Default,
            "--rebase" | "-r" => rebase_cli = Some(true),
            "--no-rebase" => rebase_cli = Some(false),
            s if s.starts_with("--rebase=") => {
                let val = s.strip_prefix("--rebase=").unwrap_or("");
                rebase_cli = Some(parse_pull_rebase_value(val, "--rebase")?);
            }
            "--autostash" => autostash_cli = Some(true),
            "--no-autostash" => autostash_cli = Some(false),
            "--no-edit" => {}
            "-q" | "--quiet" => quiet = true,
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            p => positional.push(p.to_string()),
        }
    }

    let mut repo = ops::open_repo(cwd)?;
    let (current_branch, _, is_detached) = ops::head_info(&repo);
    if is_detached {
        return Err("You are not currently on a branch.".to_string());
    }

    if positional.len() > 2 {
        return Err(format!(
            "error: unexpected positional argument '{}'",
            positional[2]
        ));
    }

    let use_rebase = resolve_pull_rebase(&repo, &current_branch, config_overrides, rebase_cli)?;
    if use_rebase && ff_mode == MergeFastForwardMode::NoFastForward {
        return Err("error: cannot combine '--rebase' and '--no-ff'".to_string());
    }
    if repo.state() != RepositoryState::Clean {
        return Err(
            "error: cannot pull: repository is not in a clean state (another operation is in progress)."
                .to_string(),
        );
    }

    let autostash = resolve_rebase_autostash(&repo, config_overrides, autostash_cli);

    let cfg = repo.config().ok();
    let remote_name = positional
        .first()
        .cloned()
        .or_else(|| {
            cfg.as_ref()
                .and_then(|c| c.get_string(&format!("branch.{}.remote", current_branch)).ok())
        })
        .unwrap_or_else(|| "origin".to_string());

    let branch_name = positional
        .get(1)
        .cloned()
        .or_else(|| {
            cfg.as_ref()
                .and_then(|c| c.get_string(&format!("branch.{}.merge", current_branch)).ok())
                .map(|m| m.strip_prefix("refs/heads/").unwrap_or(&m).to_string())
        })
        .unwrap_or_else(|| current_branch.clone());

    let _ = ensure_safe_repo_origin_url(&repo, &remote_name, auth)?;
    let fetch_refspec = if branch_name.contains(':') {
        branch_name.clone()
    } else if let Some(short_branch) = branch_name.strip_prefix("refs/heads/") {
        format!(
            "+{}:refs/remotes/{}/{}",
            branch_name, remote_name, short_branch
        )
    } else if branch_name.starts_with("refs/tags/") {
        format!("+{}:{}", branch_name, branch_name)
    } else if branch_name.starts_with("refs/") {
        branch_name.clone()
    } else if repo
        .find_reference(&format!("refs/tags/{}", branch_name))
        .is_ok()
    {
        format!("+refs/tags/{}:refs/tags/{}", branch_name, branch_name)
    } else {
        format!(
            "+refs/heads/{}:refs/remotes/{}/{}",
            branch_name, remote_name, branch_name
        )
    };

    {
        let mut remote = repo
            .find_remote(&remote_name)
            .map_err(|e| format!("failed to find remote '{}': {}", remote_name, e))?;
        let mut opts = remote::make_fetch_options(auth);
        remote
            .fetch(&[fetch_refspec.as_str()], Some(&mut opts), None)
            .map_err(|e| format!("fetch during pull failed: {}", e))?;
    }

    let mut merge_oid: Option<Oid> = None;
    let mut fallback_oid: Option<Oid> = None;
    repo.fetchhead_foreach(|_ref_name, _remote_url, oid, is_merge| {
        if fallback_oid.is_none() {
            fallback_oid = Some(*oid);
        }
        if is_merge && merge_oid.is_none() {
            merge_oid = Some(*oid);
        }
        true
    })
    .map_err(|e| format!("failed to read FETCH_HEAD: {}", e))?;

    let target_oid = match merge_oid.or(fallback_oid) {
        Some(oid) => oid,
        None => resolve_rev_single(&repo, &branch_name)?
            .peel_to_commit()
            .map_err(|e| format!("fatal: FETCH_HEAD is empty and '{}' is not a commit: {}", branch_name, e))?
            .id(),
    };

    if use_rebase {
        if ff_mode == MergeFastForwardMode::FastForwardOnly {
            let fetch_commit = repo
                .find_annotated_commit(target_oid)
                .map_err(|e| format!("failed to resolve FETCH_HEAD commit {}: {}", target_oid, e))?;
            let (analysis, _) = repo
                .merge_analysis(&[&fetch_commit])
                .map_err(|e| format!("merge analysis failed: {}", e))?;
            if !analysis.is_up_to_date() && !analysis.is_fast_forward() && !analysis.is_unborn() {
                return Err("fatal: Not possible to fast-forward, aborting.".to_string());
            }
        }
        let upstream_target = RebaseTarget::Commit(target_oid);
        return rebase_branch_onto(
            &mut repo,
            None,
            &upstream_target,
            None,
            autostash,
            quiet,
            config_overrides,
        );
    }

    let fetch_commit = repo
        .find_annotated_commit(target_oid)
        .map_err(|e| format!("failed to resolve FETCH_HEAD commit {}: {}", target_oid, e))?;

    let msg = format!("Merge branch '{}' of {}", branch_name, remote_name);
    merge_annotated_commit(&repo, &fetch_commit, &msg, ff_mode, quiet, config_overrides)
}

fn cmd_merge(
    cwd: &Path,
    args: &[String],
    config_overrides: &HashMap<String, String>,
) -> Result<String, String> {
    let mut ff_mode = MergeFastForwardMode::Default;
    let mut abort = false;
    let mut message: Option<String> = None;
    let mut quiet = false;
    let mut positional: Vec<String> = Vec::new();

    let mut i = 0;
    while i < args.len() {
        let arg = &args[i];
        match arg.as_str() {
            "--ff" => ff_mode = MergeFastForwardMode::Default,
            "--no-ff" => ff_mode = MergeFastForwardMode::NoFastForward,
            "--ff-only" => ff_mode = MergeFastForwardMode::FastForwardOnly,
            "--abort" => abort = true,
            "--no-edit" => {}
            "-q" | "--quiet" => quiet = true,
            "-m" | "--message" => {
                i += 1;
                let m = args
                    .get(i)
                    .ok_or_else(|| "option `-m' requires a message".to_string())?;
                message = Some(m.clone());
            }
            s if s.starts_with("--message=") => {
                message = Some(s.strip_prefix("--message=").unwrap_or("").to_string());
            }
            s if s.starts_with("-m") && s.len() > 2 => {
                message = Some(s.strip_prefix("-m").unwrap_or("").to_string());
            }
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            p => positional.push(p.to_string()),
        }
        i += 1;
    }

    let repo = ops::open_repo(cwd)?;

    if abort {
        if repo.state() != RepositoryState::Merge {
            return Err("fatal: There is no merge to abort (MERGE_HEAD missing).".to_string());
        }
        let head_commit = repo
            .head()
            .and_then(|h| h.peel_to_commit())
            .map_err(|e| format!("failed to resolve HEAD: {}", e))?;
        repo.reset(head_commit.as_object(), ResetType::Hard, None)
            .map_err(|e| format!("merge --abort reset failed: {}", e))?;
        let _ = repo.cleanup_state();
        return Ok(String::new());
    }

    let rev = positional
        .first()
        .ok_or_else(|| "usage: git merge [--ff|--no-ff|--ff-only|--abort] <commit>".to_string())?;
    let commit = resolve_rev_single(&repo, rev)?
        .peel_to_commit()
        .map_err(|e| format!("fatal: '{}' is not a commit: {}", rev, e))?;
    let annotated = repo
        .find_annotated_commit(commit.id())
        .map_err(|e| format!("failed to create annotated commit: {}", e))?;
    let msg = message.unwrap_or_else(|| format!("Merge '{}'", rev));
    merge_annotated_commit(&repo, &annotated, &msg, ff_mode, quiet, config_overrides)
}

fn cmd_cherry_pick(
    cwd: &Path,
    args: &[String],
    config_overrides: &HashMap<String, String>,
) -> Result<String, String> {
    let mut no_commit = false;
    let mut abort = false;
    let mut skip = false;
    let mut quiet = false;
    let mut revs: Vec<String> = Vec::new();

    for arg in args {
        match arg.as_str() {
            "-n" | "--no-commit" => no_commit = true,
            "--abort" => abort = true,
            "--skip" => skip = true,
            "-q" | "--quiet" => quiet = true,
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            r => revs.push(r.to_string()),
        }
    }

    let repo = ops::open_repo(cwd)?;

    if abort || skip {
        if repo.state() != RepositoryState::CherryPick {
            return Err("error: no cherry-pick or revert in progress".to_string());
        }
        let head_commit = repo
            .head()
            .and_then(|h| h.peel_to_commit())
            .map_err(|e| format!("failed to resolve HEAD: {}", e))?;
        repo.reset(head_commit.as_object(), ResetType::Hard, None)
            .map_err(|e| format!("cherry-pick reset failed: {}", e))?;
        let _ = repo.cleanup_state();
        return Ok(String::new());
    }

    if revs.is_empty() {
        return Err("usage: git cherry-pick [-n | --abort | --skip] <commit>...".to_string());
    }

    let sig = default_signature(&repo, config_overrides)?;
    let mut out = String::new();

    for rev in &revs {
        let commit = resolve_rev_single(&repo, rev)?
            .peel_to_commit()
            .map_err(|e| format!("fatal: '{}' is not a commit: {}", rev, e))?;
        repo.cherrypick(&commit, None)
            .map_err(|e| format!("cherry-pick '{}' failed: {}", rev, e))?;

        let mut index = repo
            .index()
            .map_err(|e| format!("failed to open index: {}", e))?;
        if index.has_conflicts() {
            return Err(
                "CONFLICT: cherry-pick failed due to conflicts; resolve conflicts or run --abort."
                    .to_string(),
            );
        }

        let tree_oid = index
            .write_tree()
            .map_err(|e| format!("failed to write tree: {}", e))?;
        let head_commit = repo
            .head()
            .and_then(|h| h.peel_to_commit())
            .map_err(|e| format!("failed to resolve HEAD: {}", e))?;

        if tree_oid == head_commit.tree_id() {
            let _ = repo.cleanup_state();
            return Err(
                "The previous cherry-pick is now empty, possibly due to conflict resolution."
                    .to_string(),
            );
        }

        if no_commit {
            let _ = repo.cleanup_state();
            continue;
        }

        let tree = repo
            .find_tree(tree_oid)
            .map_err(|e| format!("failed to load tree: {}", e))?;
        let msg = commit.message().unwrap_or("Cherry-pick commit");
        let new_oid = repo
            .commit(
                Some("HEAD"),
                &commit.author(),
                &sig,
                msg,
                &tree,
                &[&head_commit],
            )
            .map_err(|e| format!("failed to commit cherry-pick: {}", e))?;
        let _ = repo.cleanup_state();
        if !quiet {
            let summary = commit.summary().ok().flatten().unwrap_or("");
            out.push_str(&format!(
                "[{} {}] {}\n",
                ops::head_info(&repo).0,
                &new_oid.to_string()[..7],
                summary
            ));
        }
    }

    Ok(out)
}

fn cmd_clean(cwd: &Path, args: &[String]) -> Result<String, String> {
    let mut force = false;
    let mut directories = false;
    let mut dry_run = false;
    let mut quiet = false;
    let mut include_ignored = false;
    let mut saw_dd = false;
    let mut raw_paths: Vec<String> = Vec::new();

    for arg in args {
        if saw_dd {
            raw_paths.push(arg.clone());
            continue;
        }
        match arg.as_str() {
            "--" => saw_dd = true,
            "-f" | "--force" => force = true,
            "-d" => directories = true,
            "-n" | "--dry-run" => dry_run = true,
            "-q" | "--quiet" => quiet = true,
            "-x" => include_ignored = true,
            s if s.starts_with('-') && !s.starts_with("--") && s.len() > 1 => {
                for ch in s[1..].chars() {
                    match ch {
                        'f' => force = true,
                        'd' => directories = true,
                        'n' => dry_run = true,
                        'q' => quiet = true,
                        'x' => include_ignored = true,
                        _ => return Err(format!("unknown option '-{}'", ch)),
                    }
                }
            }
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            p => raw_paths.push(p.to_string()),
        }
    }

    if !force && !dry_run {
        return Err(
            "fatal: clean.requireForce defaults to true and neither -i, -n, nor -f given; refusing to clean"
                .to_string(),
        );
    }

    let repo = ops::open_repo(cwd)?;
    let workdir = repo
        .workdir()
        .ok_or_else(|| "cannot clean a bare repository".to_string())?;
    let canon_workdir = canonicalize_longest_existing_prefix(workdir);

    let pathspecs: Vec<String> = if raw_paths.is_empty() {
        Vec::new()
    } else {
        normalize_pathspecs(&repo, cwd, &raw_paths)?
            .into_iter()
            .map(|(_, norm)| norm)
            .collect()
    };

    let mut opts = StatusOptions::new();
    opts.include_untracked(true)
        .recurse_untracked_dirs(false)
        .include_ignored(include_ignored);
    for spec in &pathspecs {
        if !spec.is_empty() {
            opts.pathspec(spec);
        }
    }

    let statuses = repo
        .statuses(Some(&mut opts))
        .map_err(|e| format!("failed to inspect untracked files: {}", e))?;

    let mut candidates: Vec<String> = Vec::new();
    for entry in statuses.iter() {
        let st = entry.status();
        let is_target = st.contains(Status::WT_NEW) || (include_ignored && st.contains(Status::IGNORED));
        if !is_target {
            continue;
        }
        let Some(p) = entry.path().ok() else {
            continue;
        };
        if p == ".git" || p.starts_with(".git/") {
            continue;
        }
        if p.ends_with('/') && !directories {
            continue;
        }
        if !pathspecs.is_empty() {
            let trimmed = p.trim_end_matches('/');
            let matched = pathspecs.iter().any(|spec| {
                spec.is_empty() || trimmed == spec || trimmed.starts_with(&format!("{}/", spec))
            });
            if !matched {
                continue;
            }
        }
        candidates.push(p.to_string());
    }

    let mut out = String::new();
    for rel in candidates {
        let clean_rel = rel.trim_end_matches('/');
        let rel_path = Path::new(clean_rel);
        if rel_path
            .components()
            .any(|c| matches!(c, Component::ParentDir | Component::RootDir | Component::Prefix(_)))
        {
            continue;
        }
        let abs = workdir.join(rel_path);
        let canon_parent = abs
            .parent()
            .map(canonicalize_longest_existing_prefix)
            .unwrap_or_else(|| canon_workdir.clone());
        if !canon_parent.starts_with(&canon_workdir) {
            continue;
        }

        if dry_run {
            if !quiet {
                out.push_str(&format!("Would remove {}\n", rel));
            }
            continue;
        }

        if abs.is_dir() && !std::fs::symlink_metadata(&abs).map(|m| m.file_type().is_symlink()).unwrap_or(false) {
            std::fs::remove_dir_all(&abs)
                .map_err(|e| format!("failed to remove directory '{}': {}", rel, e))?;
        } else if abs.exists() || std::fs::symlink_metadata(&abs).is_ok() {
            std::fs::remove_file(&abs)
                .map_err(|e| format!("failed to remove file '{}': {}", rel, e))?;
        }
        if !quiet {
            out.push_str(&format!("Removing {}\n", rel));
        }
    }

    Ok(out)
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

fn cmd_rev_parse(cwd: &Path, args: &[String]) -> Result<CliOutput, String> {
    let repo = ops::open_repo(cwd)?;
    let mut abbrev_ref = false;
    let mut symbolic_full_name = false;
    let mut short_len: Option<usize> = None;
    let mut verify = false;
    let mut quiet = false;
    let mut saw_dd = false;
    let mut targets: Vec<String> = Vec::new();

    for arg in args {
        if saw_dd {
            targets.push(arg.clone());
            continue;
        }
        match arg.as_str() {
            "--" => saw_dd = true,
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
                return Ok(CliOutput::ok(format!("{}\n", trimmed)));
            }
            "--git-dir" => {
                return Ok(CliOutput::ok(format!("{}\n", repo.path().display())));
            }
            "--git-common-dir" => {
                return Ok(CliOutput::ok(format!("{}\n", repo.commondir().display())));
            }
            "--is-inside-work-tree" => {
                return Ok(CliOutput::ok(format!("{}\n", !repo.is_bare())));
            }
            "--is-bare-repository" => {
                return Ok(CliOutput::ok(format!("{}\n", repo.is_bare())));
            }
            "--show-prefix" => {
                if let Some(workdir) = repo.workdir() {
                    let canon_wd = canonicalize_longest_existing_prefix(workdir);
                    let canon_cwd = canonicalize_longest_existing_prefix(cwd);
                    if let Ok(rel) = canon_cwd.strip_prefix(&canon_wd) {
                        let s = rel.to_string_lossy();
                        if s.is_empty() {
                            return Ok(CliOutput::ok("\n".to_string()));
                        }
                        return Ok(CliOutput::ok(format!("{}/\n", s.trim_end_matches('/'))));
                    }
                }
                return Ok(CliOutput::ok("\n".to_string()));
            }
            "--abbrev-ref" => abbrev_ref = true,
            "--symbolic-full-name" => symbolic_full_name = true,
            "--verify" => verify = true,
            "-q" | "--quiet" => quiet = true,
            "--short" => short_len = Some(7),
            s if s.starts_with("--short=") => {
                let val = s.strip_prefix("--short=").unwrap_or("7");
                let parsed = val
                    .parse::<usize>()
                    .map_err(|_| format!("invalid short length '{}'", val))?;
                short_len = Some(parsed.clamp(4, 40));
            }
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            t => targets.push(t.to_string()),
        }
    }

    if targets.is_empty() {
        if verify && quiet {
            return Ok(CliOutput {
                exit_code: 1,
                stdout: String::new(),
                stderr: String::new(),
                wants_pager: false,
            });
        }
        return Err("usage: git rev-parse <args>".to_string());
    }

    if verify && targets.len() != 1 {
        if quiet {
            return Ok(CliOutput {
                exit_code: 1,
                stdout: String::new(),
                stderr: String::new(),
                wants_pager: false,
            });
        }
        return Err("fatal: Needed a single revision".to_string());
    }

    let mut out = String::new();
    for target in targets {
        let upstream_info = match translate_upstream_in_spec(&repo, &target) {
            Ok(info) => info,
            Err(e) => {
                if quiet {
                    return Ok(CliOutput {
                        exit_code: 1,
                        stdout: String::new(),
                        stderr: String::new(),
                        wants_pager: false,
                    });
                }
                return Err(e);
            }
        };
        if let Some((full_ref, short_ref, _, _)) = upstream_info {
            if !target.contains(['~', '^', ':']) {
                if symbolic_full_name {
                    out.push_str(&format!("{}\n", full_ref));
                    continue;
                }
                if abbrev_ref {
                    out.push_str(&format!("{}\n", short_ref));
                    continue;
                }
            }
        }

        if symbolic_full_name {
            let full = if target == "HEAD" {
                match repo.head() {
                    Ok(h) => h.name().ok().unwrap_or("HEAD").to_string(),
                    Err(e) if e.code() == ErrorCode::UnbornBranch => repo
                        .find_reference("HEAD")
                        .ok()
                        .and_then(|r| r.symbolic_target().ok().flatten().map(ToOwned::to_owned))
                        .unwrap_or_else(|| "HEAD".to_string()),
                    Err(_) => "HEAD".to_string(),
                }
            } else if let Ok(r) = repo.resolve_reference_from_short_name(&target) {
                r.name().ok().unwrap_or(&target).to_string()
            } else if quiet {
                return Ok(CliOutput {
                    exit_code: 1,
                    stdout: String::new(),
                    stderr: String::new(),
                    wants_pager: false,
                });
            } else {
                return Err(format!("fatal: '{}' is not a valid ref", target));
            };
            out.push_str(&format!("{}\n", full));
            continue;
        }

        if abbrev_ref {
            if target == "HEAD" {
                let (branch, _, _) = ops::head_info(&repo);
                out.push_str(&format!("{}\n", branch));
                continue;
            }
            if let Ok(r) = repo.resolve_reference_from_short_name(&target) {
                out.push_str(&format!("{}\n", r.shorthand().unwrap_or(&target)));
                continue;
            }
        }

        let obj = match resolve_rev_single(&repo, &target) {
            Ok(o) => o,
            Err(e) => {
                if quiet {
                    return Ok(CliOutput {
                        exit_code: 1,
                        stdout: String::new(),
                        stderr: String::new(),
                        wants_pager: false,
                    });
                }
                return Err(e);
            }
        };
        let oid = obj.id().to_string();
        if let Some(len) = short_len {
            out.push_str(&format!("{}\n", &oid[..len.min(oid.len())]));
        } else {
            out.push_str(&format!("{}\n", oid));
        }
    }

    Ok(CliOutput::ok(out))
}

fn cmd_tag(
    cwd: &Path,
    args: &[String],
    config_overrides: &HashMap<String, String>,
    opts: CliOptions,
) -> Result<(String, bool), String> {
    let mut list_mode = false;
    let mut delete_mode = false;
    let mut annotate = false;
    let mut force = false;
    let mut message: Option<String> = None;
    let mut points_at: Option<String> = None;
    let mut color_flag: Option<ColorWhen> = None;
    let mut positional: Vec<String> = Vec::new();

    let mut i = 0;
    while i < args.len() {
        let arg = &args[i];
        match arg.as_str() {
            "-l" | "--list" => list_mode = true,
            "-d" | "--delete" => delete_mode = true,
            "-a" | "--annotate" => annotate = true,
            "-f" | "--force" => force = true,
            "-m" | "--message" => {
                i += 1;
                let m = args
                    .get(i)
                    .ok_or_else(|| "option `-m' requires a tag message".to_string())?;
                message = Some(m.clone());
                annotate = true;
            }
            s if s.starts_with("--message=") => {
                message = Some(s.strip_prefix("--message=").unwrap_or("").to_string());
                annotate = true;
            }
            s if s.starts_with("-m") && s.len() > 2 => {
                message = Some(s.strip_prefix("-m").unwrap_or("").to_string());
                annotate = true;
            }
            "--points-at" => {
                i += 1;
                let rev = args
                    .get(i)
                    .ok_or_else(|| "option `--points-at' requires a revision".to_string())?;
                points_at = Some(rev.clone());
                list_mode = true;
            }
            s if s.starts_with("--points-at=") => {
                points_at = Some(s.strip_prefix("--points-at=").unwrap_or("").to_string());
                list_mode = true;
            }
            s if parse_color_arg(s)?.is_some() => {
                color_flag = parse_color_arg(s)?;
            }
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            p => positional.push(p.to_string()),
        }
        i += 1;
    }

    let repo = ops::open_repo(cwd)?;
    let _use_color = resolve_color(Some(&repo), config_overrides, "tag", color_flag, opts);

    if delete_mode {
        let name = positional
            .first()
            .ok_or_else(|| "usage: git tag -d <tagname>".to_string())?;
        repo.tag_delete(name)
            .map_err(|e| format!("failed to delete tag '{}': {}", name, e))?;
        return Ok((format!("Deleted tag '{}'\n", name), false));
    }

    if list_mode || (positional.is_empty() && !annotate) {
        let pattern = positional.first().map(String::as_str);
        let target_oid = match points_at.as_deref() {
            Some(rev) => Some(resolve_rev_single(&repo, rev)?.id()),
            None => None,
        };
        let tags = repo
            .tag_names(pattern)
            .map_err(|e| format!("failed to list tags: {}", e))?;
        let mut out = String::new();
        for name in tags.iter().flatten().flatten() {
            if let Some(expected_oid) = target_oid {
                let refname = format!("refs/tags/{}", name);
                let Ok(reference) = repo.find_reference(&refname) else {
                    continue;
                };
                let peeled_id = reference
                    .peel(ObjectType::Commit)
                    .map(|o| o.id())
                    .or_else(|_| reference.peel(ObjectType::Any).map(|o| o.id()))
                    .ok()
                    .or_else(|| reference.target());
                if peeled_id != Some(expected_oid) {
                    continue;
                }
            }
            out.push_str(&format!("{}\n", name));
        }
        return Ok((out, true));
    }

    let tag_name = positional
        .first()
        .ok_or_else(|| "usage: git tag [-a -m <msg>] <tagname> [<object>]".to_string())?;
    let target_spec = positional.get(1).map(String::as_str).unwrap_or("HEAD");
    let obj = resolve_rev_single(&repo, target_spec)?;

    if annotate || message.is_some() {
        let sig = default_signature(&repo, config_overrides)?;
        let msg = message.as_deref().unwrap_or(tag_name.as_str());
        repo.tag(tag_name, &obj, &sig, msg, force)
            .map_err(|e| format!("failed to create tag '{}': {}", tag_name, e))?;
    } else {
        repo.tag_lightweight(tag_name, &obj, force)
            .map_err(|e| format!("failed to create tag '{}': {}", tag_name, e))?;
    }
    Ok((String::new(), false))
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
        resolve_rev_single(&repo, spec).is_ok() || (spec == "HEAD" && is_unborn_head)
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
    if is_unborn_head && spec == "HEAD" {
        if mode != ResetType::Soft {
            let mut index = repo
                .index()
                .map_err(|e| format!("failed to open index: {}", e))?;
            index
                .clear()
                .map_err(|e| format!("failed to clear index: {}", e))?;
            index
                .write()
                .map_err(|e| format!("failed to write index: {}", e))?;
        }
        return Ok(String::new());
    }
    let obj = resolve_rev_single(&repo, spec)?;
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

fn parse_stash_index(arg: Option<&str>) -> Option<usize> {
    let raw = arg?;
    if let Some(inner) = raw.strip_prefix("stash@{").and_then(|s| s.strip_suffix('}')) {
        return inner.parse::<usize>().ok();
    }
    raw.parse::<usize>().ok()
}

fn cmd_stash(
    cwd: &Path,
    args: &[String],
    config_overrides: &HashMap<String, String>,
    opts: CliOptions,
) -> Result<(String, bool), String> {
    let mut repo = ops::open_repo(cwd)?;
    let sub = args.first().map(String::as_str).unwrap_or("push");

    match sub {
        "push" | "save" => {
            let mut msg: Option<String> = None;
            let mut i = 1;
            while i < args.len() {
                let arg = &args[i];
                match arg.as_str() {
                    "-m" | "--message" => {
                        i += 1;
                        let val = args
                            .get(i)
                            .ok_or_else(|| "option `-m' requires a message".to_string())?;
                        msg = Some(val.clone());
                    }
                    s if s.starts_with("--message=") => {
                        msg = Some(s.strip_prefix("--message=").unwrap_or("").to_string());
                    }
                    s if s.starts_with("-m") && s.len() > 2 => {
                        msg = Some(s.strip_prefix("-m").unwrap_or("").to_string());
                    }
                    s if parse_color_arg(s)?.is_some() => {}
                    s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
                    pos => {
                        if sub == "save" && msg.is_none() {
                            msg = Some(pos.to_string());
                        } else {
                            return Err(format!(
                                "error: pathspec '{}' is not supported by stash {}",
                                pos, sub
                            ));
                        }
                    }
                }
                i += 1;
            }
            let sig = default_signature(&repo, config_overrides)?;
            let mut st_opts = StatusOptions::new();
            st_opts.include_untracked(false);
            let has_changes = repo
                .statuses(Some(&mut st_opts))
                .map(|s| !s.is_empty())
                .unwrap_or(false);
            if !has_changes {
                return Ok(("No local changes to save\n".to_string(), false));
            }
            let stash_msg = msg.as_deref().unwrap_or("WIP");
            let oid = repo
                .stash_save(&sig, stash_msg, Some(StashFlags::DEFAULT))
                .map_err(|e| format!("stash save failed: {}", e))?;
            Ok((
                format!(
                    "Saved working directory and index state ({})\n",
                    &oid.to_string()[..7]
                ),
                false,
            ))
        }
        "pop" => {
            let mut reinstate_index = false;
            let mut stash_idx = 0usize;
            for arg in &args[1..] {
                if arg == "--index" {
                    reinstate_index = true;
                } else if parse_color_arg(arg)?.is_some() {
                } else if arg.starts_with('-') {
                    return Err(format!("unknown option '{}'", arg));
                } else if let Some(idx) = parse_stash_index(Some(arg.as_str())) {
                    stash_idx = idx;
                } else {
                    return Err(format!("fatal: '{}' is not a valid stash reference", arg));
                }
            }
            let mut apply_opts = StashApplyOptions::new();
            if reinstate_index {
                apply_opts.reinstantiate_index();
            }
            repo.stash_pop(stash_idx, Some(&mut apply_opts))
                .map_err(|e| format!("stash pop failed: {}", e))?;
            Ok((format!("Dropped refs/stash@{{{}}}\n", stash_idx), false))
        }
        "apply" => {
            let mut reinstate_index = false;
            let mut stash_idx = 0usize;
            for arg in &args[1..] {
                if arg == "--index" {
                    reinstate_index = true;
                } else if parse_color_arg(arg)?.is_some() {
                } else if arg.starts_with('-') {
                    return Err(format!("unknown option '{}'", arg));
                } else if let Some(idx) = parse_stash_index(Some(arg.as_str())) {
                    stash_idx = idx;
                } else {
                    return Err(format!("fatal: '{}' is not a valid stash reference", arg));
                }
            }
            let mut apply_opts = StashApplyOptions::new();
            if reinstate_index {
                apply_opts.reinstantiate_index();
            }
            repo.stash_apply(stash_idx, Some(&mut apply_opts))
                .map_err(|e| format!("stash apply failed: {}", e))?;
            Ok((String::new(), false))
        }
        "drop" => {
            let mut stash_idx = 0usize;
            for arg in &args[1..] {
                if parse_color_arg(arg)?.is_some() {
                } else if arg.starts_with('-') {
                    return Err(format!("unknown option '{}'", arg));
                } else if let Some(idx) = parse_stash_index(Some(arg.as_str())) {
                    stash_idx = idx;
                } else {
                    return Err(format!("fatal: '{}' is not a valid stash reference", arg));
                }
            }
            repo.stash_drop(stash_idx)
                .map_err(|e| format!("stash drop failed: {}", e))?;
            Ok((format!("Dropped refs/stash@{{{}}}\n", stash_idx), false))
        }
        "show" => {
            let mut diff_format = DiffOutputFormat::Stat;
            let mut color_flag: Option<ColorWhen> = None;
            let mut stash_idx = 0usize;
            for arg in &args[1..] {
                match arg.as_str() {
                    "-p" | "--patch" => diff_format = DiffOutputFormat::Patch,
                    "--stat" => diff_format = DiffOutputFormat::Stat,
                    "--numstat" => diff_format = DiffOutputFormat::NumStat,
                    "--name-only" => diff_format = DiffOutputFormat::NameOnly,
                    "--name-status" => diff_format = DiffOutputFormat::NameStatus,
                    s if parse_color_arg(s)?.is_some() => {
                        color_flag = parse_color_arg(s)?;
                    }
                    s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
                    other => {
                        if let Some(idx) = parse_stash_index(Some(other)) {
                            stash_idx = idx;
                        } else {
                            return Err(format!(
                                "fatal: '{}' is not a valid stash reference",
                                other
                            ));
                        }
                    }
                }
            }
            let use_color = resolve_color(Some(&repo), config_overrides, "stash", color_flag, opts);
            let stat_width = opts.term_cols.clamp(40, 200) as usize;
            let mut target_oid: Option<Oid> = None;
            repo.stash_foreach(|index: usize, _name: &str, oid: &Oid| {
                if index == stash_idx {
                    target_oid = Some(*oid);
                    false
                } else {
                    true
                }
            })
            .map_err(|e| format!("stash show failed: {}", e))?;
            let oid = target_oid
                .ok_or_else(|| format!("error: refs/stash@{{{}}} is not a valid reference", stash_idx))?;
            let commit = repo
                .find_commit(oid)
                .map_err(|e| format!("failed to load stash commit: {}", e))?;
            let mut diff_opts = DiffOptions::new();
            let diff = diff_commit_against_parent(&repo, &commit, &[], &mut diff_opts)?;
            let out = format_diff_output(&diff, diff_format, use_color, stat_width)?;
            Ok((out, true))
        }
        "list" => {
            let mut color_flag: Option<ColorWhen> = None;
            for arg in &args[1..] {
                if let Some(when) = parse_color_arg(arg)? {
                    color_flag = Some(when);
                } else if arg.starts_with('-') {
                    return Err(format!("unknown option '{}'", arg));
                } else {
                    return Err(format!("error: unexpected argument '{}' in stash list", arg));
                }
            }
            let use_color = resolve_color(Some(&repo), config_overrides, "stash", color_flag, opts);
            let mut lines: Vec<String> = Vec::new();
            repo.stash_foreach(|index: usize, name: &str, _oid: &Oid| {
                if use_color {
                    lines.push(format!("\x1b[33mstash@{{{}}}\x1b[m: {}\n", index, name));
                } else {
                    lines.push(format!("stash@{{{}}}: {}\n", index, name));
                }
                true
            })
            .map_err(|e| format!("stash list failed: {}", e))?;
            Ok((lines.concat(), true))
        }
        other => Err(format!("unknown stash subcommand '{}'", other)),
    }
}
