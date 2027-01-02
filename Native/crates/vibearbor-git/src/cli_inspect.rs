use crate::cli::{
    canonicalize_longest_existing_prefix, default_signature, normalize_pathspecs,
    normalize_repo_pathspec, parse_color_arg, resolve_color, resolve_path, CliOptions, CliOutput,
    ColorWhen,
};
use crate::ops;
use git2::{
    BranchType, Commit, Config, Delta, Diff, DiffFindOptions, DiffFormat, DiffOptions,
    DiffStatsFormat, ErrorCode, Object, ObjectType, Oid, Patch, Pathspec, PathspecFlags,
    Repository, Sort, Status, StatusOptions, TreeWalkMode, TreeWalkResult,
};
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::path::Path;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum DiffOutputFormat {
    Patch,
    Stat,
    ShortStat,
    NumStat,
    NameOnly,
    NameStatus,
    Raw,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum RevRangeSpec {
    Symmetric(String, String),
    Range(String, String),
    Exclude(String),
    Single(String),
}

pub(crate) fn resolve_upstream_full_ref(
    repo: &Repository,
    local_branch_name: &str,
) -> Option<(String, String, Oid)> {
    if let Ok(branch) = repo.find_branch(local_branch_name, BranchType::Local) {
        if let Ok(upstream) = branch.upstream() {
            let full = upstream.get().name().ok().map(ToOwned::to_owned);
            let shorthand = upstream.name().ok().flatten().map(ToOwned::to_owned);
            let oid = upstream
                .get()
                .target()
                .or_else(|| upstream.get().peel_to_commit().ok().map(|c| c.id()));
            if let (Some(full_name), Some(short), Some(id)) = (full, shorthand, oid) {
                return Some((full_name, short, id));
            }
        }
    }

    let cfg = repo.config().ok()?;
    let remote = cfg
        .get_string(&format!("branch.{}.remote", local_branch_name))
        .ok()?;
    let merge = cfg
        .get_string(&format!("branch.{}.merge", local_branch_name))
        .ok()?;
    if remote.trim().is_empty() || merge.trim().is_empty() {
        return None;
    }

    let (full_ref, short) = if remote == "." {
        let short = merge.strip_prefix("refs/heads/").unwrap_or(&merge).to_string();
        (merge, short)
    } else {
        let branch_short = merge.strip_prefix("refs/heads/").unwrap_or(&merge);
        let short = format!("{}/{}", remote, branch_short);
        let full = format!("refs/remotes/{}", short);
        (full, short)
    };

    let reference = repo.find_reference(&full_ref).ok()?;
    let oid = reference
        .target()
        .or_else(|| reference.peel_to_commit().ok().map(|c| c.id()))?;
    Some((full_ref, short, oid))
}

pub(crate) fn resolve_upstream_ref(
    repo: &Repository,
    local_branch_name: &str,
) -> Option<(String, Oid)> {
    resolve_upstream_full_ref(repo, local_branch_name).map(|(_, short, oid)| (short, oid))
}

pub(crate) fn current_local_branch_name(repo: &Repository) -> Result<String, String> {
    match repo.head() {
        Ok(head) => {
            if repo.head_detached().unwrap_or(false) {
                return Err("fatal: HEAD does not point to a branch".to_string());
            }
            head.shorthand()
                .ok()
                .map(ToOwned::to_owned)
                .ok_or_else(|| "fatal: HEAD does not point to a valid branch".to_string())
        }
        Err(e) if e.code() == ErrorCode::UnbornBranch => {
            let head_ref = repo
                .find_reference("HEAD")
                .map_err(|_| "fatal: HEAD does not point to a branch".to_string())?;
            let sym = head_ref
                .symbolic_target()
                .ok()
                .flatten()
                .ok_or_else(|| "fatal: HEAD does not point to a branch".to_string())?;
            Ok(sym.strip_prefix("refs/heads/").unwrap_or(sym).to_string())
        }
        Err(e) => Err(format!("fatal: failed to read HEAD: {}", e)),
    }
}

pub(crate) fn translate_upstream_in_spec(
    repo: &Repository,
    spec: &str,
) -> Result<Option<(String, String, String, Oid)>, String> {
    let rev_part_end = spec.find(':').unwrap_or(spec.len());
    let rev_part = &spec[..rev_part_end];

    let (at_idx, token_len) = if let Some(idx) = rev_part.find("@{upstream}") {
        (idx, "@{upstream}".len())
    } else if let Some(idx) = rev_part.find("@{u}") {
        (idx, "@{u}".len())
    } else {
        return Ok(None);
    };

    let prefix = &spec[..at_idx];
    let suffix = &spec[at_idx + token_len..];

    let branch_name = if prefix.is_empty() {
        current_local_branch_name(repo)?
    } else {
        prefix.to_string()
    };

    let (full_ref, short, oid) = resolve_upstream_full_ref(repo, &branch_name).ok_or_else(|| {
        format!(
            "fatal: no upstream configured for branch '{}'",
            branch_name
        )
    })?;

    Ok(Some((
        full_ref,
        short,
        format!("{}{}", oid, suffix),
        oid,
    )))
}

pub(crate) fn resolve_rev_single<'repo>(
    repo: &'repo Repository,
    spec: &str,
) -> Result<Object<'repo>, String> {
    let effective_spec = match translate_upstream_in_spec(repo, spec)? {
        Some((_, _, translated, _)) => translated,
        None => spec.to_string(),
    };

    if let Some(rev_only) = effective_spec.strip_suffix(':') {
        let target = if rev_only.is_empty() { "HEAD" } else { rev_only };
        let obj = repo
            .revparse_single(target)
            .map_err(|e| format!("fatal: ambiguous argument '{}': {}", spec, e))?;
        let tree = obj
            .peel_to_tree()
            .map_err(|e| format!("fatal: '{}' is not a tree-ish: {}", spec, e))?;
        return Ok(tree.into_object());
    }

    repo.revparse_single(&effective_spec)
        .map_err(|e| format!("fatal: ambiguous argument '{}': {}", spec, e))
}

pub(crate) fn parse_rev_range(spec: &str) -> Option<RevRangeSpec> {
    if spec == ".." || spec.contains("../") || spec.contains("/..") {
        return None;
    }
    if let Some((left, right)) = spec.split_once("...") {
        if right.starts_with('/') || left.ends_with('/') {
            return None;
        }
        let l = if left.is_empty() { "HEAD" } else { left };
        let r = if right.is_empty() { "HEAD" } else { right };
        return Some(RevRangeSpec::Symmetric(l.to_string(), r.to_string()));
    }
    if let Some((left, right)) = spec.split_once("..") {
        if right.starts_with('/') || left.ends_with('/') {
            return None;
        }
        let l = if left.is_empty() { "HEAD" } else { left };
        let r = if right.is_empty() { "HEAD" } else { right };
        return Some(RevRangeSpec::Range(l.to_string(), r.to_string()));
    }
    if let Some(rest) = spec.strip_prefix('^') {
        if !rest.is_empty() {
            return Some(RevRangeSpec::Exclude(rest.to_string()));
        }
    }
    Some(RevRangeSpec::Single(spec.to_string()))
}

/// Howard Hinnant's civil_from_days algorithm (days since 1970-01-01 -> (year, month, day)).
fn civil_from_days(z: i64) -> (i64, u32, u32) {
    let z = z + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = y + if m <= 2 { 1 } else { 0 };
    (y, m as u32, d as u32)
}

#[derive(Debug, Clone, Copy)]
enum DateStyle {
    Default,
    IsoLike,
    IsoStrict,
}

fn format_git_time(time: git2::Time, style: DateStyle) -> String {
    let offset_mins = time.offset_minutes();
    let local_secs = time.seconds() + (offset_mins as i64) * 60;
    let days = local_secs.div_euclid(86_400);
    let rem = local_secs.rem_euclid(86_400);
    let hour = rem / 3600;
    let min = (rem % 3600) / 60;
    let sec = rem % 60;
    let (year, month, day) = civil_from_days(days);

    let abs_mins = offset_mins.abs();
    let off_h = abs_mins / 60;
    let off_m = abs_mins % 60;
    let sign = if offset_mins < 0 { '-' } else { '+' };

    match style {
        DateStyle::IsoStrict => {
            if offset_mins == 0 {
                format!(
                    "{:04}-{:02}-{:02}T{:02}:{:02}:{:02}Z",
                    year, month, day, hour, min, sec
                )
            } else {
                format!(
                    "{:04}-{:02}-{:02}T{:02}:{:02}:{:02}{}{:02}:{:02}",
                    year, month, day, hour, min, sec, sign, off_h, off_m
                )
            }
        }
        DateStyle::IsoLike => {
            format!(
                "{:04}-{:02}-{:02} {:02}:{:02}:{:02} {}{:02}{:02}",
                year, month, day, hour, min, sec, sign, off_h, off_m
            )
        }
        DateStyle::Default => {
            const WDAYS: [&str; 7] = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
            const MONTHS: [&str; 12] = [
                "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
            ];
            let wday = WDAYS[((days + 4).rem_euclid(7)) as usize];
            let mon = MONTHS[(month.saturating_sub(1) as usize).min(11)];
            format!(
                "{} {} {} {:02}:{:02}:{:02} {:04} {}{:02}{:02}",
                wday, mon, day, hour, min, sec, year, sign, off_h, off_m
            )
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum DecorateKind {
    HeadAttached(String),
    HeadDetached,
    LocalBranch(String),
    RemoteBranch(String),
    Tag(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct DecorateEntry {
    pub kind: DecorateKind,
    pub label: String,
}

pub(crate) fn build_decorate_map(repo: &Repository) -> HashMap<Oid, Vec<DecorateEntry>> {
    let mut map: HashMap<Oid, Vec<DecorateEntry>> = HashMap::new();
    let mut head_branch_name: Option<String> = None;

    if let Ok(head) = repo.head() {
        if let Some(head_oid) = head.target().or_else(|| head.peel_to_commit().ok().map(|c| c.id())) {
            if repo.head_detached().unwrap_or(false) {
                map.entry(head_oid).or_default().push(DecorateEntry {
                    kind: DecorateKind::HeadDetached,
                    label: "HEAD".to_string(),
                });
            } else if let Ok(short) = head.shorthand() {
                head_branch_name = Some(short.to_string());
                map.entry(head_oid).or_default().push(DecorateEntry {
                    kind: DecorateKind::HeadAttached(short.to_string()),
                    label: format!("HEAD -> {}", short),
                });
            }
        }
    }

    if let Ok(refs) = repo.references() {
        for r in refs.flatten() {
            let Ok(name) = r.name().map(ToOwned::to_owned) else {
                continue;
            };
            if name == "HEAD" || name.ends_with("/HEAD") {
                continue;
            }
            let oid = match r.peel_to_commit() {
                Ok(c) => c.id(),
                Err(_) => match r.target() {
                    Some(id) => id,
                    None => continue,
                },
            };
            if let Some(local) = name.strip_prefix("refs/heads/") {
                if head_branch_name.as_deref() == Some(local) {
                    continue;
                }
                map.entry(oid).or_default().push(DecorateEntry {
                    kind: DecorateKind::LocalBranch(local.to_string()),
                    label: local.to_string(),
                });
            } else if let Some(remote) = name.strip_prefix("refs/remotes/") {
                map.entry(oid).or_default().push(DecorateEntry {
                    kind: DecorateKind::RemoteBranch(remote.to_string()),
                    label: remote.to_string(),
                });
            } else if let Some(tag) = name.strip_prefix("refs/tags/") {
                map.entry(oid).or_default().push(DecorateEntry {
                    kind: DecorateKind::Tag(tag.to_string()),
                    label: format!("tag: {}", tag),
                });
            }
        }
    }

    map
}

fn format_decorations(entries: &[DecorateEntry], use_color: bool, with_parens: bool) -> String {
    if entries.is_empty() {
        return String::new();
    }
    if !use_color {
        let joined: Vec<&str> = entries.iter().map(|e| e.label.as_str()).collect();
        return if with_parens {
            format!(" ({})", joined.join(", "))
        } else {
            joined.join(", ")
        };
    }

    let mut out = String::new();
    if with_parens {
        out.push_str(" \x1b[33m(");
    }
    for (idx, entry) in entries.iter().enumerate() {
        if idx > 0 {
            out.push_str("\x1b[33m, ");
        }
        match &entry.kind {
            DecorateKind::HeadDetached => {
                out.push_str("\x1b[1;36mHEAD\x1b[m");
            }
            DecorateKind::HeadAttached(branch) => {
                out.push_str("\x1b[1;36mHEAD -> \x1b[1;32m");
                out.push_str(branch);
                out.push_str("\x1b[m");
            }
            DecorateKind::LocalBranch(branch) => {
                out.push_str("\x1b[1;32m");
                out.push_str(branch);
                out.push_str("\x1b[m");
            }
            DecorateKind::RemoteBranch(remote) => {
                out.push_str("\x1b[1;31m");
                out.push_str(remote);
                out.push_str("\x1b[m");
            }
            DecorateKind::Tag(tag) => {
                out.push_str("\x1b[1;33mtag: ");
                out.push_str(tag);
                out.push_str("\x1b[m");
            }
        }
    }
    if with_parens {
        out.push_str("\x1b[33m)\x1b[m");
    }
    out
}

fn split_subject_and_body(raw_msg: &str) -> (&str, &str) {
    let trimmed = raw_msg.trim_end_matches('\n');
    match trimmed.split_once('\n') {
        Some((first, rest)) => (first.trim_end_matches('\r'), rest.trim_start_matches(['\r', '\n'])),
        None => (trimmed.trim_end_matches('\r'), ""),
    }
}

fn short_oid(oid: Oid) -> String {
    let s = oid.to_string();
    s[..s.len().min(7)].to_string()
}

fn parse_format_color_spec(spec: &str) -> Option<String> {
    let trimmed = spec.trim();
    if trimmed.eq_ignore_ascii_case("reset") {
        return Some("\x1b[m".to_string());
    }
    if trimmed.eq_ignore_ascii_case("auto") {
        return Some(String::new());
    }
    let cleaned = trimmed
        .strip_prefix("auto,")
        .or_else(|| trimmed.strip_prefix("always,"))
        .unwrap_or(trimmed);
    let mut params: Vec<&'static str> = Vec::new();

    for tok in cleaned.split(|c: char| c.is_ascii_whitespace() || c == ',') {
        let t = tok.trim();
        if t.is_empty() || t.eq_ignore_ascii_case("auto") || t.eq_ignore_ascii_case("always") {
            continue;
        }
        if t.eq_ignore_ascii_case("reset") {
            return Some("\x1b[m".to_string());
        }
        if t.eq_ignore_ascii_case("bold") {
            params.push("1");
        } else if t.eq_ignore_ascii_case("dim") {
            params.push("2");
        } else if t.eq_ignore_ascii_case("ul") || t.eq_ignore_ascii_case("underline") {
            params.push("4");
        } else if t.eq_ignore_ascii_case("reverse") {
            params.push("7");
        } else if t.eq_ignore_ascii_case("black") {
            params.push("30");
        } else if t.eq_ignore_ascii_case("red") {
            params.push("31");
        } else if t.eq_ignore_ascii_case("green") {
            params.push("32");
        } else if t.eq_ignore_ascii_case("yellow") {
            params.push("33");
        } else if t.eq_ignore_ascii_case("blue") {
            params.push("34");
        } else if t.eq_ignore_ascii_case("magenta") {
            params.push("35");
        } else if t.eq_ignore_ascii_case("cyan") {
            params.push("36");
        } else if t.eq_ignore_ascii_case("white") {
            params.push("37");
        } else {
            return None;
        }
    }

    if params.is_empty() {
        None
    } else {
        Some(format!("\x1b[{}m", params.join(";")))
    }
}

pub(crate) fn format_commit(
    commit: &Commit<'_>,
    format_str: &str,
    decorate_map: Option<&HashMap<Oid, Vec<DecorateEntry>>>,
    use_color: bool,
) -> String {
    let mut out: Vec<u8> = Vec::with_capacity(format_str.len() + 64);
    let bytes = format_str.as_bytes();
    let mut i = 0;
    let mut color_open = false;

    let raw_msg = commit.message().unwrap_or("");
    let (subject, body) = split_subject_and_body(raw_msg);
    let author = commit.author();
    let committer = commit.committer();

    while i < bytes.len() {
        if bytes[i] != b'%' {
            out.push(bytes[i]);
            i += 1;
            continue;
        }
        if i + 1 >= bytes.len() {
            out.push(b'%');
            break;
        }
        match bytes[i + 1] {
            b'H' => {
                out.extend_from_slice(commit.id().to_string().as_bytes());
                i += 2;
            }
            b'h' => {
                out.extend_from_slice(short_oid(commit.id()).as_bytes());
                i += 2;
            }
            b'T' => {
                out.extend_from_slice(commit.tree_id().to_string().as_bytes());
                i += 2;
            }
            b't' => {
                out.extend_from_slice(short_oid(commit.tree_id()).as_bytes());
                i += 2;
            }
            b'P' => {
                let ps: Vec<String> = commit.parent_ids().map(|id| id.to_string()).collect();
                out.extend_from_slice(ps.join(" ").as_bytes());
                i += 2;
            }
            b'p' => {
                let ps: Vec<String> = commit.parent_ids().map(short_oid).collect();
                out.extend_from_slice(ps.join(" ").as_bytes());
                i += 2;
            }
            b'a' if i + 2 < bytes.len() => match bytes[i + 2] {
                b'n' => {
                    out.extend_from_slice(author.name().unwrap_or("").as_bytes());
                    i += 3;
                }
                b'e' => {
                    out.extend_from_slice(author.email().unwrap_or("").as_bytes());
                    i += 3;
                }
                b'd' => {
                    out.extend_from_slice(
                        format_git_time(author.when(), DateStyle::Default).as_bytes(),
                    );
                    i += 3;
                }
                b'i' => {
                    out.extend_from_slice(
                        format_git_time(author.when(), DateStyle::IsoLike).as_bytes(),
                    );
                    i += 3;
                }
                b'I' => {
                    out.extend_from_slice(
                        format_git_time(author.when(), DateStyle::IsoStrict).as_bytes(),
                    );
                    i += 3;
                }
                b't' => {
                    out.extend_from_slice(author.when().seconds().to_string().as_bytes());
                    i += 3;
                }
                other => {
                    out.extend_from_slice(&[b'%', b'a', other]);
                    i += 3;
                }
            },
            b'c' if i + 2 < bytes.len() => match bytes[i + 2] {
                b'n' => {
                    out.extend_from_slice(committer.name().unwrap_or("").as_bytes());
                    i += 3;
                }
                b'e' => {
                    out.extend_from_slice(committer.email().unwrap_or("").as_bytes());
                    i += 3;
                }
                b'd' => {
                    out.extend_from_slice(
                        format_git_time(committer.when(), DateStyle::Default).as_bytes(),
                    );
                    i += 3;
                }
                b'i' => {
                    out.extend_from_slice(
                        format_git_time(committer.when(), DateStyle::IsoLike).as_bytes(),
                    );
                    i += 3;
                }
                b'I' => {
                    out.extend_from_slice(
                        format_git_time(committer.when(), DateStyle::IsoStrict).as_bytes(),
                    );
                    i += 3;
                }
                b't' => {
                    out.extend_from_slice(committer.when().seconds().to_string().as_bytes());
                    i += 3;
                }
                other => {
                    out.extend_from_slice(&[b'%', b'c', other]);
                    i += 3;
                }
            },
            b'C' => {
                if i + 2 < bytes.len() && bytes[i + 2] == b'(' {
                    if let Some(rel_end) = bytes[i + 3..].iter().position(|&b| b == b')') {
                        let end = i + 3 + rel_end;
                        let spec = std::str::from_utf8(&bytes[i + 3..end]).unwrap_or("");
                        if let Some(ansi) = parse_format_color_spec(spec) {
                            if use_color && !ansi.is_empty() {
                                out.extend_from_slice(ansi.as_bytes());
                                color_open = ansi != "\x1b[m";
                            }
                            i = end + 1;
                            continue;
                        }
                    }
                } else if bytes[i..].starts_with(b"%Cblack") {
                    if use_color {
                        out.extend_from_slice(b"\x1b[30m");
                        color_open = true;
                    }
                    i += 7;
                    continue;
                } else if bytes[i..].starts_with(b"%Cred") {
                    if use_color {
                        out.extend_from_slice(b"\x1b[31m");
                        color_open = true;
                    }
                    i += 5;
                    continue;
                } else if bytes[i..].starts_with(b"%Cgreen") {
                    if use_color {
                        out.extend_from_slice(b"\x1b[32m");
                        color_open = true;
                    }
                    i += 7;
                    continue;
                } else if bytes[i..].starts_with(b"%Cyellow") {
                    if use_color {
                        out.extend_from_slice(b"\x1b[33m");
                        color_open = true;
                    }
                    i += 8;
                    continue;
                } else if bytes[i..].starts_with(b"%Cblue") {
                    if use_color {
                        out.extend_from_slice(b"\x1b[34m");
                        color_open = true;
                    }
                    i += 6;
                    continue;
                } else if bytes[i..].starts_with(b"%Cmagenta") {
                    if use_color {
                        out.extend_from_slice(b"\x1b[35m");
                        color_open = true;
                    }
                    i += 9;
                    continue;
                } else if bytes[i..].starts_with(b"%Ccyan") {
                    if use_color {
                        out.extend_from_slice(b"\x1b[36m");
                        color_open = true;
                    }
                    i += 6;
                    continue;
                } else if bytes[i..].starts_with(b"%Cwhite") {
                    if use_color {
                        out.extend_from_slice(b"\x1b[37m");
                        color_open = true;
                    }
                    i += 7;
                    continue;
                } else if bytes[i..].starts_with(b"%Creset") {
                    if use_color {
                        out.extend_from_slice(b"\x1b[m");
                        color_open = false;
                    }
                    i += 7;
                    continue;
                }
                out.extend_from_slice(b"%C");
                i += 2;
            }
            b's' => {
                out.extend_from_slice(subject.as_bytes());
                i += 2;
            }
            b'b' => {
                out.extend_from_slice(body.as_bytes());
                i += 2;
            }
            b'B' => {
                out.extend_from_slice(raw_msg.as_bytes());
                i += 2;
            }
            b'd' => {
                if let Some(refs) = decorate_map.and_then(|m| m.get(&commit.id())) {
                    if !refs.is_empty() {
                        let rendered = format_decorations(refs, use_color, true);
                        out.extend_from_slice(rendered.as_bytes());
                        if use_color {
                            color_open = false;
                        }
                    }
                }
                i += 2;
            }
            b'D' => {
                if let Some(refs) = decorate_map.and_then(|m| m.get(&commit.id())) {
                    if !refs.is_empty() {
                        let rendered = format_decorations(refs, use_color, false);
                        out.extend_from_slice(rendered.as_bytes());
                        if use_color {
                            color_open = false;
                        }
                    }
                }
                i += 2;
            }
            b'n' => {
                if use_color && color_open {
                    out.extend_from_slice(b"\x1b[m");
                    color_open = false;
                }
                out.push(b'\n');
                i += 2;
            }
            b'%' => {
                out.push(b'%');
                i += 2;
            }
            b'x' if i + 3 < bytes.len() => {
                if let (Some(hi), Some(lo)) = (
                    (bytes[i + 2] as char).to_digit(16),
                    (bytes[i + 3] as char).to_digit(16),
                ) {
                    out.push(((hi << 4) | lo) as u8);
                    i += 4;
                } else {
                    out.extend_from_slice(&[b'%', b'x']);
                    i += 2;
                }
            }
            other => {
                out.push(b'%');
                out.push(other);
                i += 2;
            }
        }
    }

    if use_color && color_open {
        out.extend_from_slice(b"\x1b[m");
    }

    String::from_utf8_lossy(&out).into_owned()
}

pub(crate) fn diff_commit_against_parent<'repo>(
    repo: &'repo Repository,
    commit: &Commit<'repo>,
    pathspecs: &[String],
    opts: &mut DiffOptions,
) -> Result<Diff<'repo>, String> {
    for p in pathspecs {
        if !p.is_empty() {
            opts.pathspec(p);
        }
    }
    let parent_tree = if commit.parent_count() > 0 {
        Some(
            commit
                .parent(0)
                .and_then(|p| p.tree())
                .map_err(|e| format!("failed to load parent tree: {}", e))?,
        )
    } else {
        None
    };
    let commit_tree = commit
        .tree()
        .map_err(|e| format!("failed to load commit tree: {}", e))?;
    repo.diff_tree_to_tree(parent_tree.as_ref(), Some(&commit_tree), Some(opts))
        .map_err(|e| format!("failed to compute commit diff: {}", e))
}

fn split_line_eol(raw: &str) -> (&str, &str) {
    if let Some(stripped) = raw.strip_suffix("\r\n") {
        (stripped, "\r\n")
    } else if let Some(stripped) = raw.strip_suffix('\n') {
        (stripped, "\n")
    } else {
        (raw, "")
    }
}

fn push_ansi_lines(out: &mut String, raw: &str, ansi_prefix: &str) {
    for seg in raw.split_inclusive('\n') {
        let (body, eol) = split_line_eol(seg);
        if body.is_empty() {
            out.push_str(eol);
        } else {
            out.push_str(ansi_prefix);
            out.push_str(body);
            out.push_str("\x1b[m");
            out.push_str(eol);
        }
    }
}

fn push_ansi_single_line(
    out: &mut String,
    prefix_char: Option<char>,
    raw: &str,
    ansi_prefix: &str,
) {
    let (body, eol) = split_line_eol(raw);
    out.push_str(ansi_prefix);
    if let Some(ch) = prefix_char {
        out.push(ch);
    }
    out.push_str(body);
    out.push_str("\x1b[m");
    out.push_str(eol);
}

fn push_hunk_header_line(out: &mut String, raw: &str) {
    let (body, eol) = split_line_eol(raw);
    if let Some(after_open) = body.strip_prefix("@@") {
        if let Some(end_rel) = after_open.find("@@") {
            let split_at = 2 + end_rel + 2;
            let (hunk_range, trailing_ctx) = body.split_at(split_at);
            out.push_str("\x1b[36m");
            out.push_str(hunk_range);
            out.push_str("\x1b[m");
            out.push_str(trailing_ctx);
            out.push_str(eol);
            return;
        }
    }
    out.push_str("\x1b[36m");
    out.push_str(body);
    out.push_str("\x1b[m");
    out.push_str(eol);
}

fn colorize_diff_stat_output(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len() + 64);
    for seg in raw.split_inclusive('\n') {
        let (body, eol) = split_line_eol(seg);
        let Some((left, right)) = body.split_once('|') else {
            out.push_str(seg);
            continue;
        };
        out.push_str(left);
        out.push('|');
        let bytes = right.as_bytes();
        let mut idx = 0;
        while idx < bytes.len() {
            if bytes[idx] == b'+' {
                let start = idx;
                while idx < bytes.len() && bytes[idx] == b'+' {
                    idx += 1;
                }
                out.push_str("\x1b[32m");
                out.push_str(&right[start..idx]);
                out.push_str("\x1b[m");
            } else if bytes[idx] == b'-' {
                let start = idx;
                while idx < bytes.len() && bytes[idx] == b'-' {
                    idx += 1;
                }
                out.push_str("\x1b[31m");
                out.push_str(&right[start..idx]);
                out.push_str("\x1b[m");
            } else {
                let ch = right[idx..].chars().next().unwrap();
                out.push(ch);
                idx += ch.len_utf8();
            }
        }
        out.push_str(eol);
    }
    out
}

fn colorize_no_index_patch(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len() + 64);
    for seg in raw.split_inclusive('\n') {
        let (body, eol) = split_line_eol(seg);
        if body.starts_with("diff --git ")
            || body.starts_with("index ")
            || body.starts_with("--- ")
            || body.starts_with("+++ ")
            || body.starts_with("new file mode ")
            || body.starts_with("deleted file mode ")
            || body.starts_with("old mode ")
            || body.starts_with("new mode ")
            || body.starts_with("rename ")
            || body.starts_with("Binary files ")
        {
            out.push_str("\x1b[1m");
            out.push_str(body);
            out.push_str("\x1b[m");
            out.push_str(eol);
        } else if body.starts_with("@@") {
            push_hunk_header_line(&mut out, seg);
        } else if body.starts_with('+') {
            out.push_str("\x1b[32m");
            out.push_str(body);
            out.push_str("\x1b[m");
            out.push_str(eol);
        } else if body.starts_with('-') {
            out.push_str("\x1b[31m");
            out.push_str(body);
            out.push_str("\x1b[m");
            out.push_str(eol);
        } else {
            out.push_str(seg);
        }
    }
    out
}

pub(crate) fn format_diff_output(
    diff: &Diff<'_>,
    mode: DiffOutputFormat,
    use_color: bool,
    stat_width: usize,
) -> Result<String, String> {
    match mode {
        DiffOutputFormat::Patch => {
            let mut out = String::new();
            diff.print(DiffFormat::Patch, |_delta, _hunk, line| {
                let origin = line.origin();
                let content = String::from_utf8_lossy(line.content());
                if !use_color {
                    if origin == '+' || origin == '-' || origin == ' ' {
                        out.push(origin);
                    }
                    out.push_str(&content);
                    return true;
                }
                match origin {
                    'F' | 'B' => push_ansi_lines(&mut out, &content, "\x1b[1m"),
                    'H' => push_hunk_header_line(&mut out, &content),
                    '+' => push_ansi_single_line(&mut out, Some('+'), &content, "\x1b[32m"),
                    '-' => push_ansi_single_line(&mut out, Some('-'), &content, "\x1b[31m"),
                    ' ' => {
                        out.push(' ');
                        out.push_str(&content);
                    }
                    _ => out.push_str(&content),
                }
                true
            })
            .map_err(|e| format!("failed to format patch: {}", e))?;
            Ok(out)
        }
        DiffOutputFormat::Raw => {
            let mut out = String::new();
            diff.print(DiffFormat::Raw, |_delta, _hunk, line| {
                out.push_str(&String::from_utf8_lossy(line.content()));
                true
            })
            .map_err(|e| format!("failed to format raw diff: {}", e))?;
            Ok(out)
        }
        DiffOutputFormat::Stat => {
            let stats = diff
                .stats()
                .map_err(|e| format!("failed to compute diff stats: {}", e))?;
            let buf = stats
                .to_buf(DiffStatsFormat::FULL, stat_width)
                .map_err(|e| format!("failed to format diff stats: {}", e))?;
            let raw = String::from_utf8_lossy(buf.as_ref()).into_owned();
            if use_color {
                Ok(colorize_diff_stat_output(&raw))
            } else {
                Ok(raw)
            }
        }
        DiffOutputFormat::ShortStat => {
            let stats = diff
                .stats()
                .map_err(|e| format!("failed to compute diff stats: {}", e))?;
            let buf = stats
                .to_buf(DiffStatsFormat::SHORT, stat_width)
                .map_err(|e| format!("failed to format shortstat: {}", e))?;
            Ok(String::from_utf8_lossy(buf.as_ref()).into_owned())
        }
        DiffOutputFormat::NumStat => {
            let mut out = String::new();
            for idx in 0..diff.deltas().len() {
                let Some(delta) = diff.get_delta(idx) else {
                    continue;
                };
                let path = delta
                    .new_file()
                    .path()
                    .or_else(|| delta.old_file().path())
                    .map(|p| p.to_string_lossy().into_owned())
                    .unwrap_or_default();
                if delta.flags().is_binary() {
                    out.push_str(&format!("-\t-\t{}\n", path));
                } else if let Some(patch) =
                    Patch::from_diff(diff, idx).map_err(|e| format!("patch error: {}", e))?
                {
                    let (_, adds, dels) = patch
                        .line_stats()
                        .map_err(|e| format!("line_stats error: {}", e))?;
                    out.push_str(&format!("{}\t{}\t{}\n", adds, dels, path));
                } else {
                    out.push_str(&format!("0\t0\t{}\n", path));
                }
            }
            Ok(out)
        }
        DiffOutputFormat::NameOnly => {
            let mut out = String::new();
            for delta in diff.deltas() {
                if let Some(p) = delta.new_file().path().or_else(|| delta.old_file().path()) {
                    out.push_str(&format!("{}\n", p.to_string_lossy()));
                }
            }
            Ok(out)
        }
        DiffOutputFormat::NameStatus => {
            let mut out = String::new();
            for delta in diff.deltas() {
                let old_p = delta
                    .old_file()
                    .path()
                    .map(|p| p.to_string_lossy().into_owned())
                    .unwrap_or_default();
                let new_p = delta
                    .new_file()
                    .path()
                    .map(|p| p.to_string_lossy().into_owned())
                    .unwrap_or_default();
                match delta.status() {
                    Delta::Added => out.push_str(&format!("A\t{}\n", new_p)),
                    Delta::Deleted => out.push_str(&format!("D\t{}\n", old_p)),
                    Delta::Modified => out.push_str(&format!("M\t{}\n", new_p)),
                    Delta::Renamed => out.push_str(&format!("R100\t{}\t{}\n", old_p, new_p)),
                    Delta::Copied => out.push_str(&format!("C100\t{}\t{}\n", old_p, new_p)),
                    Delta::Typechange => out.push_str(&format!("T\t{}\n", new_p)),
                    Delta::Conflicted => out.push_str(&format!("U\t{}\n", new_p)),
                    _ => {
                        if !new_p.is_empty() {
                            out.push_str(&format!("M\t{}\n", new_p));
                        }
                    }
                }
            }
            Ok(out)
        }
    }
}

fn is_existing_or_tracked_path(repo: &Repository, cwd: &Path, raw: &str) -> bool {
    let abs = resolve_path(cwd, raw);
    if abs.exists() {
        return true;
    }
    let Ok(norm) = normalize_repo_pathspec(repo, cwd, raw) else {
        return false;
    };
    if norm.is_empty() {
        return true;
    }
    if let Ok(index) = repo.index() {
        let dir_prefix = format!("{}/", norm);
        for entry in index.iter() {
            let p = String::from_utf8_lossy(&entry.path);
            if p == norm || p.starts_with(&dir_prefix) {
                return true;
            }
        }
    }
    if let Ok(head_tree) = repo.head().and_then(|h| h.peel_to_tree()) {
        if head_tree.get_path(Path::new(&norm)).is_ok() {
            return true;
        }
    }
    false
}

fn push_range_to_revwalk(
    repo: &Repository,
    revwalk: &mut git2::Revwalk<'_>,
    range: &RevRangeSpec,
) -> Result<(), String> {
    match range {
        RevRangeSpec::Single(s) => {
            let commit = resolve_rev_single(repo, s)?
                .peel_to_commit()
                .map_err(|e| format!("fatal: '{}' is not a commit: {}", s, e))?;
            revwalk
                .push(commit.id())
                .map_err(|e| format!("revwalk push failed: {}", e))?;
        }
        RevRangeSpec::Exclude(s) => {
            let commit = resolve_rev_single(repo, s)?
                .peel_to_commit()
                .map_err(|e| format!("fatal: '{}' is not a commit: {}", s, e))?;
            revwalk
                .hide(commit.id())
                .map_err(|e| format!("revwalk hide failed: {}", e))?;
        }
        RevRangeSpec::Range(a, b) => {
            let a_id = resolve_rev_single(repo, a)?
                .peel_to_commit()
                .map_err(|e| format!("fatal: '{}' is not a commit: {}", a, e))?
                .id();
            let b_id = resolve_rev_single(repo, b)?
                .peel_to_commit()
                .map_err(|e| format!("fatal: '{}' is not a commit: {}", b, e))?
                .id();
            revwalk
                .push(b_id)
                .map_err(|e| format!("revwalk push failed: {}", e))?;
            revwalk
                .hide(a_id)
                .map_err(|e| format!("revwalk hide failed: {}", e))?;
        }
        RevRangeSpec::Symmetric(a, b) => {
            let a_id = resolve_rev_single(repo, a)?
                .peel_to_commit()
                .map_err(|e| format!("fatal: '{}' is not a commit: {}", a, e))?
                .id();
            let b_id = resolve_rev_single(repo, b)?
                .peel_to_commit()
                .map_err(|e| format!("fatal: '{}' is not a commit: {}", b, e))?
                .id();
            revwalk
                .push(a_id)
                .map_err(|e| format!("revwalk push failed: {}", e))?;
            revwalk
                .push(b_id)
                .map_err(|e| format!("revwalk push failed: {}", e))?;
            if let Ok(bases) = repo.merge_bases(a_id, b_id) {
                for base in bases.iter() {
                    let _ = revwalk.hide(*base);
                }
            }
        }
    }
    Ok(())
}

fn can_resolve_range(repo: &Repository, range: &RevRangeSpec) -> bool {
    match range {
        RevRangeSpec::Single(s) | RevRangeSpec::Exclude(s) => resolve_rev_single(repo, s)
            .and_then(|o| o.peel_to_commit().map_err(|e| e.to_string()))
            .is_ok(),
        RevRangeSpec::Range(a, b) | RevRangeSpec::Symmetric(a, b) => {
            resolve_rev_single(repo, a)
                .and_then(|o| o.peel_to_commit().map_err(|e| e.to_string()))
                .is_ok()
                && resolve_rev_single(repo, b)
                    .and_then(|o| o.peel_to_commit().map_err(|e| e.to_string()))
                    .is_ok()
        }
    }
}

fn format_default_medium_commit(
    commit: &Commit<'_>,
    decorate_map: Option<&HashMap<Oid, Vec<DecorateEntry>>>,
    use_color: bool,
) -> String {
    let mut out = String::new();
    let dec = decorate_map
        .and_then(|m| m.get(&commit.id()))
        .map(|v| format_decorations(v, use_color, true))
        .unwrap_or_default();
    if use_color {
        out.push_str(&format!("\x1b[33mcommit {}\x1b[m{}\n", commit.id(), dec));
    } else {
        out.push_str(&format!("commit {}{}\n", commit.id(), dec));
    }
    if commit.parent_count() > 1 {
        let parents: Vec<String> = commit.parent_ids().map(short_oid).collect();
        out.push_str(&format!("Merge: {}\n", parents.join(" ")));
    }
    let author = commit.author();
    out.push_str(&format!(
        "Author: {} <{}>\n",
        author.name().unwrap_or(""),
        author.email().unwrap_or("")
    ));
    out.push_str(&format!(
        "Date:   {}\n\n",
        format_git_time(author.when(), DateStyle::Default)
    ));
    let msg = commit.message().unwrap_or("");
    if !msg.is_empty() {
        for line in msg.trim_end_matches('\n').split('\n') {
            if line.is_empty() {
                out.push('\n');
            } else {
                out.push_str("    ");
                out.push_str(line);
                out.push('\n');
            }
        }
    }
    out.push('\n');
    out
}

fn parse_pretty_format_arg(raw: &str) -> Result<Option<String>, String> {
    if let Some(fmt) = raw.strip_prefix("format:") {
        return Ok(Some(fmt.to_string()));
    }
    if let Some(fmt) = raw.strip_prefix("tformat:") {
        return Ok(Some(fmt.to_string()));
    }
    match raw {
        "oneline" => Ok(Some("%H %s".to_string())),
        "short" => Ok(Some("commit %H%nAuthor: %an <%ae>%n%n    %s%n".to_string())),
        "medium" => Ok(None),
        "full" => Ok(Some(
            "commit %H%nAuthor: %an <%ae>%nCommit: %cn <%ce>%n%n    %s%n".to_string(),
        )),
        "fuller" => Ok(Some(
            "commit %H%nAuthor:     %an <%ae>%nAuthorDate: %ad%nCommit:     %cn <%ce>%nCommitDate: %cd%n%n    %s%n"
                .to_string(),
        )),
        other => Ok(Some(other.to_string())),
    }
}

pub(crate) fn cmd_log(
    cwd: &Path,
    args: &[String],
    config_overrides: &HashMap<String, String>,
    opts: CliOptions,
) -> Result<CliOutput, String> {
    let mut limit: Option<usize> = None;
    let mut skip: usize = 0;
    let mut oneline = false;
    let mut custom_format: Option<String> = None;
    let mut diff_format: Option<DiffOutputFormat> = None;
    let mut no_patch = false;
    let mut decorate: Option<bool> = None;
    let mut color_flag: Option<ColorWhen> = None;
    let mut all_refs = false;
    let mut all_branches = false;
    let mut all_tags = false;
    let mut all_remotes = false;
    let mut first_parent = false;
    let mut reverse = false;
    let mut no_merges = false;
    let mut merges_only = false;
    let mut grep_pattern: Option<String> = None;
    let mut author_pattern: Option<String> = None;
    let mut ignore_case = false;
    let mut saw_dd = false;
    let mut before_dd: Vec<String> = Vec::new();
    let mut after_dd: Vec<String> = Vec::new();

    let mut i = 0;
    while i < args.len() {
        let arg = &args[i];
        if saw_dd {
            after_dd.push(arg.clone());
            i += 1;
            continue;
        }
        match arg.as_str() {
            "--" => saw_dd = true,
            "-n" | "--max-count" => {
                i += 1;
                let val = args
                    .get(i)
                    .ok_or_else(|| format!("option `{}' requires a numeric count", arg))?;
                limit = Some(
                    val.parse::<usize>()
                        .map_err(|_| format!("invalid log count '{}'", val))?,
                );
            }
            s if s.starts_with("--max-count=") => {
                let val = s.strip_prefix("--max-count=").unwrap_or("");
                limit = Some(
                    val.parse::<usize>()
                        .map_err(|_| format!("invalid log count '{}'", val))?,
                );
            }
            s if s.starts_with("-n") && s.len() > 2 => {
                let val = s.strip_prefix("-n").unwrap_or("");
                limit = Some(
                    val.parse::<usize>()
                        .map_err(|_| format!("invalid log count '{}'", val))?,
                );
            }
            s if s.starts_with('-') && s.len() > 1 && s[1..].chars().all(|c| c.is_ascii_digit()) => {
                limit = Some(
                    s[1..]
                        .parse::<usize>()
                        .map_err(|_| format!("invalid log count '{}'", s))?,
                );
            }
            "--skip" => {
                i += 1;
                let val = args
                    .get(i)
                    .ok_or_else(|| "option `--skip' requires a count".to_string())?;
                skip = val
                    .parse::<usize>()
                    .map_err(|_| format!("invalid skip count '{}'", val))?;
            }
            s if s.starts_with("--skip=") => {
                let val = s.strip_prefix("--skip=").unwrap_or("");
                skip = val
                    .parse::<usize>()
                    .map_err(|_| format!("invalid skip count '{}'", val))?;
            }
            "--oneline" => oneline = true,
            "--format" | "--pretty" => {
                i += 1;
                let val = args
                    .get(i)
                    .ok_or_else(|| format!("option `{}' requires a format string", arg))?;
                custom_format = parse_pretty_format_arg(val)?;
            }
            s if s.starts_with("--format=") => {
                let val = s.strip_prefix("--format=").unwrap_or("");
                custom_format = parse_pretty_format_arg(val)?;
            }
            s if s.starts_with("--pretty=") => {
                let val = s.strip_prefix("--pretty=").unwrap_or("");
                custom_format = parse_pretty_format_arg(val)?;
            }
            "--stat" => diff_format = Some(DiffOutputFormat::Stat),
            "--shortstat" => diff_format = Some(DiffOutputFormat::ShortStat),
            "--numstat" => diff_format = Some(DiffOutputFormat::NumStat),
            "--name-only" => diff_format = Some(DiffOutputFormat::NameOnly),
            "--name-status" => diff_format = Some(DiffOutputFormat::NameStatus),
            "-p" | "--patch" => diff_format = Some(DiffOutputFormat::Patch),
            "-s" | "--no-patch" => no_patch = true,
            "--decorate" | "--decorate=short" | "--decorate=full" | "--decorate=auto" => {
                decorate = Some(true);
            }
            "--no-decorate" | "--decorate=no" => decorate = Some(false),
            "--graph" => {}
            s if parse_color_arg(s)?.is_some() => {
                color_flag = parse_color_arg(s)?;
            }
            "--all" => all_refs = true,
            "--branches" => all_branches = true,
            "--tags" => all_tags = true,
            "--remotes" => all_remotes = true,
            "--first-parent" => first_parent = true,
            "--reverse" => reverse = true,
            "--no-merges" => no_merges = true,
            "--merges" => merges_only = true,
            "-i" | "--regexp-ignore-case" => ignore_case = true,
            "--grep" => {
                i += 1;
                let val = args
                    .get(i)
                    .ok_or_else(|| "option `--grep' requires a pattern".to_string())?;
                grep_pattern = Some(val.clone());
            }
            s if s.starts_with("--grep=") => {
                grep_pattern = Some(s.strip_prefix("--grep=").unwrap_or("").to_string());
            }
            "--author" => {
                i += 1;
                let val = args
                    .get(i)
                    .ok_or_else(|| "option `--author' requires a pattern".to_string())?;
                author_pattern = Some(val.clone());
            }
            s if s.starts_with("--author=") => {
                author_pattern = Some(s.strip_prefix("--author=").unwrap_or("").to_string());
            }
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            pos => before_dd.push(pos.to_string()),
        }
        i += 1;
    }

    let repo = ops::open_repo(cwd)?;

    let mut revs: Vec<RevRangeSpec> = Vec::new();
    let mut raw_paths: Vec<String> = Vec::new();
    let mut parsing_paths = false;

    for raw in &before_dd {
        if parsing_paths {
            raw_paths.push(raw.clone());
            continue;
        }
        if let Some(range) = parse_rev_range(raw) {
            if can_resolve_range(&repo, &range) {
                revs.push(range);
                continue;
            }
            if matches!(range, RevRangeSpec::Exclude(_)) {
                return Err(format!(
                    "fatal: ambiguous argument '{}': unknown revision or path not in the working tree.",
                    raw
                ));
            }
        }
        if !saw_dd && is_existing_or_tracked_path(&repo, cwd, raw) {
            parsing_paths = true;
            raw_paths.push(raw.clone());
        } else {
            return Err(format!(
                "fatal: ambiguous argument '{}': unknown revision or path not in the working tree.",
                raw
            ));
        }
    }
    raw_paths.extend(after_dd);

    let pathspecs: Vec<String> = if raw_paths.is_empty() {
        Vec::new()
    } else {
        normalize_pathspecs(&repo, cwd, &raw_paths)?
            .into_iter()
            .map(|(_, norm)| norm)
            .collect()
    };

    let mut revwalk = repo
        .revwalk()
        .map_err(|e| format!("failed to create revwalk: {}", e))?;

    let mut sort = Sort::TIME | Sort::TOPOLOGICAL;
    if reverse {
        sort |= Sort::REVERSE;
    }
    revwalk
        .set_sorting(sort)
        .map_err(|e| format!("failed to set log sorting: {}", e))?;
    if first_parent {
        revwalk
            .simplify_first_parent()
            .map_err(|e| format!("failed to enable first-parent walk: {}", e))?;
    }

    let has_ref_glob = all_refs || all_branches || all_tags || all_remotes;
    if all_refs {
        revwalk
            .push_glob("*")
            .map_err(|e| format!("revwalk push_glob failed: {}", e))?;
    }
    if all_branches {
        revwalk
            .push_glob("refs/heads/*")
            .map_err(|e| format!("revwalk push_glob failed: {}", e))?;
    }
    if all_tags {
        revwalk
            .push_glob("refs/tags/*")
            .map_err(|e| format!("revwalk push_glob failed: {}", e))?;
    }
    if all_remotes {
        revwalk
            .push_glob("refs/remotes/*")
            .map_err(|e| format!("revwalk push_glob failed: {}", e))?;
    }

    for range in &revs {
        push_range_to_revwalk(&repo, &mut revwalk, range)?;
    }

    if revs.is_empty() && !has_ref_glob {
        if revwalk.push_head().is_err() {
            return Err("your current branch does not have any commits yet".to_string());
        }
    }

    let effective_decorate = decorate.unwrap_or(opts.stdout_is_tty);
    let use_color = resolve_color(Some(&repo), config_overrides, "log", color_flag, opts);
    let stat_width = opts.term_cols.clamp(40, 200) as usize;

    let need_decorate = effective_decorate
        || custom_format
            .as_deref()
            .is_some_and(|f| f.contains("%d") || f.contains("%D"));
    let decorate_map = if need_decorate {
        Some(build_decorate_map(&repo))
    } else {
        None
    };

    let grep_cmp = grep_pattern.as_ref().map(|p| {
        if ignore_case {
            p.to_lowercase()
        } else {
            p.clone()
        }
    });
    let author_cmp = author_pattern.as_ref().map(|p| {
        if ignore_case {
            p.to_lowercase()
        } else {
            p.clone()
        }
    });

    let effective_diff = if no_patch { None } else { diff_format };
    let mut out = String::new();
    let mut matched_idx = 0usize;
    let mut emitted = 0usize;

    for oid_res in revwalk {
        if let Some(max) = limit {
            if emitted >= max {
                break;
            }
        }
        let oid = oid_res.map_err(|e| format!("revwalk error: {}", e))?;
        let commit = repo
            .find_commit(oid)
            .map_err(|e| format!("failed to load commit {}: {}", oid, e))?;

        if no_merges && commit.parent_count() > 1 {
            continue;
        }
        if merges_only && commit.parent_count() <= 1 {
            continue;
        }
        if let Some(ref pat) = author_cmp {
            let author = commit.author();
            let hay = format!(
                "{} <{}>",
                author.name().unwrap_or(""),
                author.email().unwrap_or("")
            );
            let hay_cmp = if ignore_case { hay.to_lowercase() } else { hay };
            if !hay_cmp.contains(pat) {
                continue;
            }
        }
        if let Some(ref pat) = grep_cmp {
            let msg = commit.message().unwrap_or("");
            let hay_cmp = if ignore_case {
                msg.to_lowercase()
            } else {
                msg.to_string()
            };
            if !hay_cmp.contains(pat) {
                continue;
            }
        }

        let cached_diff = if !pathspecs.is_empty() || effective_diff.is_some() {
            let mut diff_opts = DiffOptions::new();
            let diff = diff_commit_against_parent(&repo, &commit, &pathspecs, &mut diff_opts)?;
            if !pathspecs.is_empty() && diff.deltas().len() == 0 {
                continue;
            }
            Some(diff)
        } else {
            None
        };

        if matched_idx < skip {
            matched_idx += 1;
            continue;
        }
        matched_idx += 1;
        emitted += 1;

        if let Some(ref fmt) = custom_format {
            out.push_str(&format_commit(&commit, fmt, decorate_map.as_ref(), use_color));
            out.push('\n');
        } else if oneline {
            let fmt = match (use_color, effective_decorate) {
                (true, true) => "%C(yellow)%h%C(reset)%d %s",
                (true, false) => "%C(yellow)%h%C(reset) %s",
                (false, true) => "%h%d %s",
                (false, false) => "%h %s",
            };
            out.push_str(&format_commit(&commit, fmt, decorate_map.as_ref(), use_color));
            out.push('\n');
        } else {
            out.push_str(&format_default_medium_commit(
                &commit,
                decorate_map.as_ref(),
                use_color,
            ));
        }

        if let (Some(mode), Some(diff)) = (effective_diff, cached_diff.as_ref()) {
            let diff_txt = format_diff_output(diff, mode, use_color, stat_width)?;
            if !diff_txt.is_empty() {
                out.push_str(&diff_txt);
                if !diff_txt.ends_with('\n') {
                    out.push('\n');
                }
                if !oneline && custom_format.is_none() {
                    out.push('\n');
                }
            }
        }
    }

    Ok(CliOutput::ok(out))
}

pub(crate) fn cmd_show(
    cwd: &Path,
    args: &[String],
    config_overrides: &HashMap<String, String>,
    opts: CliOptions,
) -> Result<CliOutput, String> {
    let mut no_patch = false;
    let mut diff_format = DiffOutputFormat::Patch;
    let mut oneline = false;
    let mut custom_format: Option<String> = None;
    let mut context_lines: Option<u32> = None;
    let mut color_flag: Option<ColorWhen> = None;
    let mut saw_dd = false;
    let mut targets: Vec<String> = Vec::new();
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
            "--" => saw_dd = true,
            "-s" | "--no-patch" => no_patch = true,
            "--stat" => diff_format = DiffOutputFormat::Stat,
            "--shortstat" => diff_format = DiffOutputFormat::ShortStat,
            "--numstat" => diff_format = DiffOutputFormat::NumStat,
            "--name-only" => diff_format = DiffOutputFormat::NameOnly,
            "--name-status" => diff_format = DiffOutputFormat::NameStatus,
            "--oneline" => oneline = true,
            "--format" | "--pretty" => {
                i += 1;
                let val = args
                    .get(i)
                    .ok_or_else(|| format!("option `{}' requires a format string", arg))?;
                custom_format = parse_pretty_format_arg(val)?;
            }
            s if s.starts_with("--format=") => {
                custom_format = parse_pretty_format_arg(s.strip_prefix("--format=").unwrap_or(""))?;
            }
            s if s.starts_with("--pretty=") => {
                custom_format = parse_pretty_format_arg(s.strip_prefix("--pretty=").unwrap_or(""))?;
            }
            "--unified" => {
                i += 1;
                let val = args
                    .get(i)
                    .ok_or_else(|| "option `--unified' requires a count".to_string())?;
                context_lines = Some(
                    val.parse::<u32>()
                        .map_err(|_| format!("invalid unified context '{}'", val))?,
                );
            }
            s if s.starts_with("--unified=") => {
                let val = s.strip_prefix("--unified=").unwrap_or("");
                context_lines = Some(
                    val.parse::<u32>()
                        .map_err(|_| format!("invalid unified context '{}'", val))?,
                );
            }
            s if s.starts_with("-U") && s.len() > 2 => {
                let val = s.strip_prefix("-U").unwrap_or("");
                context_lines = Some(
                    val.parse::<u32>()
                        .map_err(|_| format!("invalid unified context '{}'", val))?,
                );
            }
            s if parse_color_arg(s)?.is_some() => {
                color_flag = parse_color_arg(s)?;
            }
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            t => targets.push(t.to_string()),
        }
        i += 1;
    }

    if targets.is_empty() {
        targets.push("HEAD".to_string());
    }

    let repo = ops::open_repo(cwd)?;
    let pathspecs: Vec<String> = if raw_paths.is_empty() {
        Vec::new()
    } else {
        normalize_pathspecs(&repo, cwd, &raw_paths)?
            .into_iter()
            .map(|(_, norm)| norm)
            .collect()
    };

    let need_decorate = custom_format
        .as_deref()
        .is_some_and(|f| f.contains("%d") || f.contains("%D"));
    let decorate_map = if need_decorate {
        Some(build_decorate_map(&repo))
    } else {
        None
    };

    let use_color = resolve_color(Some(&repo), config_overrides, "show", color_flag, opts);
    let stat_width = opts.term_cols.clamp(40, 200) as usize;

    let mut out = String::new();
    for target in &targets {
        let obj = resolve_rev_single(&repo, target)?;
        render_show_object(
            &repo,
            target,
            &obj,
            custom_format.as_deref(),
            oneline,
            no_patch,
            diff_format,
            context_lines,
            &pathspecs,
            decorate_map.as_ref(),
            use_color,
            stat_width,
            &mut out,
        )?;
    }

    Ok(CliOutput::ok(out))
}

#[allow(clippy::too_many_arguments)]
fn render_show_object(
    repo: &Repository,
    spec: &str,
    obj: &Object<'_>,
    custom_format: Option<&str>,
    oneline: bool,
    no_patch: bool,
    diff_format: DiffOutputFormat,
    context_lines: Option<u32>,
    pathspecs: &[String],
    decorate_map: Option<&HashMap<Oid, Vec<DecorateEntry>>>,
    use_color: bool,
    stat_width: usize,
    out: &mut String,
) -> Result<(), String> {
    match obj.kind() {
        Some(ObjectType::Blob) => {
            if let Some(blob) = obj.as_blob() {
                out.push_str(&String::from_utf8_lossy(blob.content()));
            }
        }
        Some(ObjectType::Tree) => {
            if let Some(tree) = obj.as_tree() {
                if use_color {
                    out.push_str(&format!("\x1b[33mtree {}\x1b[m\n\n", spec));
                } else {
                    out.push_str(&format!("tree {}\n\n", spec));
                }
                for entry in tree.iter() {
                    let name = entry.name().unwrap_or("");
                    if entry.kind() == Some(ObjectType::Tree) {
                        out.push_str(&format!("{}/\n", name));
                    } else {
                        out.push_str(&format!("{}\n", name));
                    }
                }
            }
        }
        Some(ObjectType::Tag) => {
            if let Some(tag) = obj.as_tag() {
                let tag_name = tag.name().unwrap_or(spec);
                if use_color {
                    out.push_str(&format!("\x1b[33mtag {}\x1b[m\n", tag_name));
                } else {
                    out.push_str(&format!("tag {}\n", tag_name));
                }
                if let Some(tagger) = tag.tagger() {
                    out.push_str(&format!(
                        "Tagger: {} <{}>\n",
                        tagger.name().unwrap_or(""),
                        tagger.email().unwrap_or("")
                    ));
                    out.push_str(&format!(
                        "Date:   {}\n",
                        format_git_time(tagger.when(), DateStyle::Default)
                    ));
                }
                if let Ok(Some(msg)) = tag.message() {
                    out.push('\n');
                    out.push_str(msg);
                    if !msg.ends_with('\n') {
                        out.push('\n');
                    }
                }
                out.push('\n');
                let target = tag
                    .target()
                    .map_err(|e| format!("failed to peel tag '{}': {}", spec, e))?;
                render_show_object(
                    repo,
                    spec,
                    &target,
                    custom_format,
                    oneline,
                    no_patch,
                    diff_format,
                    context_lines,
                    pathspecs,
                    decorate_map,
                    use_color,
                    stat_width,
                    out,
                )?;
            }
        }
        Some(ObjectType::Commit) => {
            if let Some(commit) = obj.as_commit() {
                if let Some(fmt) = custom_format {
                    out.push_str(&format_commit(commit, fmt, decorate_map, use_color));
                    out.push('\n');
                } else if oneline {
                    let fmt = if use_color {
                        "%C(yellow)%h%C(reset) %s"
                    } else {
                        "%h %s"
                    };
                    out.push_str(&format_commit(commit, fmt, decorate_map, use_color));
                    out.push('\n');
                } else {
                    out.push_str(&format_default_medium_commit(commit, decorate_map, use_color));
                }

                if !no_patch {
                    let mut diff_opts = DiffOptions::new();
                    if let Some(ctx) = context_lines {
                        diff_opts.context_lines(ctx);
                    }
                    let diff = diff_commit_against_parent(repo, commit, pathspecs, &mut diff_opts)?;
                    let diff_txt = format_diff_output(&diff, diff_format, use_color, stat_width)?;
                    out.push_str(&diff_txt);
                }
            }
        }
        other => {
            return Err(format!("unsupported object type {:?} for '{}'", other, spec));
        }
    }
    Ok(())
}

pub(crate) fn cmd_diff(
    cwd: &Path,
    args: &[String],
    config_overrides: &HashMap<String, String>,
    opts: CliOptions,
) -> Result<CliOutput, String> {
    let mut cached = false;
    let mut diff_format = DiffOutputFormat::Patch;
    let mut context_lines: Option<u32> = None;
    let mut ignore_all_space = false;
    let mut ignore_space_change = false;
    let mut show_binary = false;
    let mut no_index = false;
    let mut find_renames = false;
    let mut color_flag: Option<ColorWhen> = None;
    let mut saw_dd = false;
    let mut before_dd: Vec<String> = Vec::new();
    let mut after_dd: Vec<String> = Vec::new();

    let mut i = 0;
    while i < args.len() {
        let arg = &args[i];
        if saw_dd {
            after_dd.push(arg.clone());
            i += 1;
            continue;
        }
        match arg.as_str() {
            "--" => saw_dd = true,
            "--cached" | "--staged" => cached = true,
            "--stat" => diff_format = DiffOutputFormat::Stat,
            "--shortstat" => diff_format = DiffOutputFormat::ShortStat,
            "--numstat" => diff_format = DiffOutputFormat::NumStat,
            "--name-only" => diff_format = DiffOutputFormat::NameOnly,
            "--name-status" => diff_format = DiffOutputFormat::NameStatus,
            "--binary" => show_binary = true,
            "--no-index" => no_index = true,
            "-w" | "--ignore-all-space" => ignore_all_space = true,
            "-b" | "--ignore-space-change" => ignore_space_change = true,
            "-M" | "--find-renames" => find_renames = true,
            s if s.starts_with("-M") && s.len() > 2 => find_renames = true,
            s if s.starts_with("--find-renames=") => find_renames = true,
            "--unified" => {
                i += 1;
                let val = args
                    .get(i)
                    .ok_or_else(|| "option `--unified' requires a count".to_string())?;
                context_lines = Some(
                    val.parse::<u32>()
                        .map_err(|_| format!("invalid unified context '{}'", val))?,
                );
            }
            s if s.starts_with("--unified=") => {
                let val = s.strip_prefix("--unified=").unwrap_or("");
                context_lines = Some(
                    val.parse::<u32>()
                        .map_err(|_| format!("invalid unified context '{}'", val))?,
                );
            }
            s if s.starts_with("-U") && s.len() > 2 => {
                let val = s.strip_prefix("-U").unwrap_or("");
                context_lines = Some(
                    val.parse::<u32>()
                        .map_err(|_| format!("invalid unified context '{}'", val))?,
                );
            }
            s if parse_color_arg(s)?.is_some() => {
                color_flag = parse_color_arg(s)?;
            }
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            pos => before_dd.push(pos.to_string()),
        }
        i += 1;
    }

    let mut diff_opts = DiffOptions::new();
    if let Some(ctx) = context_lines {
        diff_opts.context_lines(ctx);
    }
    if ignore_all_space {
        diff_opts.ignore_whitespace(true);
    }
    if ignore_space_change {
        diff_opts.ignore_whitespace_change(true);
    }
    if show_binary {
        diff_opts.show_binary(true);
    }

    if no_index {
        let mut files = before_dd;
        files.extend(after_dd);
        if files.len() != 2 {
            return Err("usage: git diff --no-index [--] <path> <path>".to_string());
        }
        let canon_cwd = canonicalize_longest_existing_prefix(cwd);
        let canon_workdir = ops::open_repo(cwd)
            .ok()
            .and_then(|r| r.workdir().map(canonicalize_longest_existing_prefix));
        let left_raw = &files[0];
        let right_raw = &files[1];
        let read_side = |raw: &str| -> Result<Vec<u8>, String> {
            if raw == "/dev/null" {
                return Ok(Vec::new());
            }
            let p = resolve_path(cwd, raw);
            let canon_p = std::fs::canonicalize(&p)
                .map_err(|e| format!("Could not access '{}': {}", raw, e))?;
            if !canon_p.starts_with(&canon_cwd)
                || canon_workdir
                    .as_ref()
                    .is_some_and(|wd| !canon_p.starts_with(wd))
            {
                return Err(format!("fatal: '{}' is outside allowed directory", raw));
            }
            let meta = std::fs::metadata(&canon_p)
                .map_err(|e| format!("Could not access '{}': {}", raw, e))?;
            if !meta.is_file() {
                return Err(format!("error: '{}' is not a regular file", raw));
            }
            std::fs::read(&canon_p).map_err(|e| format!("Could not access '{}': {}", raw, e))
        };
        let left_bytes = read_side(left_raw)?;
        let right_bytes = read_side(right_raw)?;
        if left_bytes == right_bytes {
            return Ok(CliOutput::ok(String::new()));
        }
        let old_p = if left_raw == "/dev/null" {
            None
        } else {
            Some(Path::new(left_raw))
        };
        let new_p = if right_raw == "/dev/null" {
            None
        } else {
            Some(Path::new(right_raw))
        };
        let mut patch = Patch::from_buffers(
            &left_bytes,
            old_p,
            &right_bytes,
            new_p,
            Some(&mut diff_opts),
        )
        .map_err(|e| format!("failed to compute --no-index diff: {}", e))?;

        let repo_opt = ops::open_repo(cwd).ok();
        let use_color = resolve_color(repo_opt.as_ref(), config_overrides, "diff", color_flag, opts);

        let out = match diff_format {
            DiffOutputFormat::NameOnly => format!("{}\n", right_raw),
            DiffOutputFormat::NumStat => {
                let (_, adds, dels) = patch
                    .line_stats()
                    .map_err(|e| format!("line_stats failed: {}", e))?;
                format!("{}\t{}\t{}\n", adds, dels, right_raw)
            }
            DiffOutputFormat::NameStatus => {
                if left_raw == "/dev/null" {
                    format!("A\t{}\n", right_raw)
                } else if right_raw == "/dev/null" {
                    format!("D\t{}\n", left_raw)
                } else {
                    format!("M\t{}\n", right_raw)
                }
            }
            _ => {
                let buf = patch
                    .to_buf()
                    .map_err(|e| format!("failed to render patch: {}", e))?;
                let raw = String::from_utf8_lossy(buf.as_ref()).into_owned();
                if use_color {
                    colorize_no_index_patch(&raw)
                } else {
                    raw
                }
            }
        };
        return Ok(CliOutput {
            exit_code: 1,
            stdout: out,
            stderr: String::new(),
            wants_pager: false,
        });
    }

    let repo = ops::open_repo(cwd)?;

    enum DiffTarget {
        TwoDot(String, String),
        ThreeDot(String, String),
        Revs(Vec<String>),
    }

    let mut target = DiffTarget::Revs(Vec::new());
    let mut raw_paths: Vec<String> = Vec::new();
    let mut parsing_paths = false;

    for raw in &before_dd {
        if parsing_paths {
            raw_paths.push(raw.clone());
            continue;
        }
        if let DiffTarget::Revs(ref mut revs) = target {
            if revs.is_empty() {
                if let Some(RevRangeSpec::Symmetric(a, b)) = parse_rev_range(raw) {
                    if resolve_rev_single(&repo, &a).is_ok()
                        && resolve_rev_single(&repo, &b).is_ok()
                    {
                        target = DiffTarget::ThreeDot(a, b);
                        parsing_paths = true;
                        continue;
                    }
                } else if let Some(RevRangeSpec::Range(a, b)) = parse_rev_range(raw) {
                    if resolve_rev_single(&repo, &a).is_ok()
                        && resolve_rev_single(&repo, &b).is_ok()
                    {
                        target = DiffTarget::TwoDot(a, b);
                        parsing_paths = true;
                        continue;
                    }
                }
            }
            if revs.len() < 2 {
                if resolve_rev_single(&repo, raw)
                    .and_then(|o| o.peel_to_tree().map_err(|e| e.to_string()))
                    .is_ok()
                {
                    revs.push(raw.clone());
                    continue;
                }
            }
        }
        if !saw_dd && is_existing_or_tracked_path(&repo, cwd, raw) {
            parsing_paths = true;
            raw_paths.push(raw.clone());
        } else {
            return Err(format!(
                "fatal: ambiguous argument '{}': unknown revision or path not in the working tree.",
                raw
            ));
        }
    }
    raw_paths.extend(after_dd);

    if !raw_paths.is_empty() {
        for (_, norm) in normalize_pathspecs(&repo, cwd, &raw_paths)? {
            if !norm.is_empty() {
                diff_opts.pathspec(&norm);
            }
        }
    }

    let mut diff = match target {
        DiffTarget::TwoDot(a, b) => {
            let t_a = resolve_rev_single(&repo, &a)?
                .peel_to_tree()
                .map_err(|e| format!("'{}' is not a tree-ish: {}", a, e))?;
            let t_b = resolve_rev_single(&repo, &b)?
                .peel_to_tree()
                .map_err(|e| format!("'{}' is not a tree-ish: {}", b, e))?;
            repo.diff_tree_to_tree(Some(&t_a), Some(&t_b), Some(&mut diff_opts))
        }
        DiffTarget::ThreeDot(a, b) => {
            let c_a = resolve_rev_single(&repo, &a)?
                .peel_to_commit()
                .map_err(|e| format!("'{}' is not a commit: {}", a, e))?;
            let c_b = resolve_rev_single(&repo, &b)?
                .peel_to_commit()
                .map_err(|e| format!("'{}' is not a commit: {}", b, e))?;
            let base_id = repo
                .merge_base(c_a.id(), c_b.id())
                .map_err(|e| format!("failed to find merge base for '{}...{}': {}", a, b, e))?;
            let t_base = repo
                .find_commit(base_id)
                .and_then(|c| c.tree())
                .map_err(|e| format!("failed to load merge base tree: {}", e))?;
            let t_b = c_b
                .tree()
                .map_err(|e| format!("failed to load tree for '{}': {}", b, e))?;
            repo.diff_tree_to_tree(Some(&t_base), Some(&t_b), Some(&mut diff_opts))
        }
        DiffTarget::Revs(revs) => match revs.as_slice() {
            [a, b] => {
                let t_a = resolve_rev_single(&repo, a)?
                    .peel_to_tree()
                    .map_err(|e| format!("'{}' is not a tree-ish: {}", a, e))?;
                let t_b = resolve_rev_single(&repo, b)?
                    .peel_to_tree()
                    .map_err(|e| format!("'{}' is not a tree-ish: {}", b, e))?;
                repo.diff_tree_to_tree(Some(&t_a), Some(&t_b), Some(&mut diff_opts))
            }
            [a] => {
                let t_a = resolve_rev_single(&repo, a)?
                    .peel_to_tree()
                    .map_err(|e| format!("'{}' is not a tree-ish: {}", a, e))?;
                if cached {
                    repo.diff_tree_to_index(Some(&t_a), None, Some(&mut diff_opts))
                } else {
                    repo.diff_tree_to_workdir_with_index(Some(&t_a), Some(&mut diff_opts))
                }
            }
            [] => {
                if cached {
                    let head_tree = repo.head().ok().and_then(|h| h.peel_to_tree().ok());
                    repo.diff_tree_to_index(head_tree.as_ref(), None, Some(&mut diff_opts))
                } else {
                    repo.diff_index_to_workdir(None, Some(&mut diff_opts))
                }
            }
            _ => unreachable!(),
        },
    }
    .map_err(|e| format!("failed to compute diff: {}", e))?;

    if find_renames {
        let mut find_opts = DiffFindOptions::new();
        find_opts.renames(true);
        let _ = diff.find_similar(Some(&mut find_opts));
    }

    let use_color = resolve_color(Some(&repo), config_overrides, "diff", color_flag, opts);
    let stat_width = opts.term_cols.clamp(40, 200) as usize;
    let out = format_diff_output(&diff, diff_format, use_color, stat_width)?;
    Ok(CliOutput::ok(out))
}

pub(crate) fn cmd_diff_tree(
    cwd: &Path,
    args: &[String],
    config_overrides: &HashMap<String, String>,
    opts: CliOptions,
) -> Result<CliOutput, String> {
    let mut diff_format: Option<DiffOutputFormat> = None;
    let mut no_commit_id = false;
    let mut show_binary = false;
    let mut recursive = false;
    let mut root_flag = false;
    let mut find_renames = false;
    let mut color_flag: Option<ColorWhen> = None;
    let mut saw_dd = false;
    let mut before_dd: Vec<String> = Vec::new();
    let mut after_dd: Vec<String> = Vec::new();

    for arg in args {
        if saw_dd {
            after_dd.push(arg.clone());
            continue;
        }
        match arg.as_str() {
            "--" => saw_dd = true,
            "-p" | "--patch" => diff_format = Some(DiffOutputFormat::Patch),
            "--no-commit-id" => no_commit_id = true,
            "--name-only" => diff_format = Some(DiffOutputFormat::NameOnly),
            "--name-status" => diff_format = Some(DiffOutputFormat::NameStatus),
            "--stat" => diff_format = Some(DiffOutputFormat::Stat),
            "--shortstat" => diff_format = Some(DiffOutputFormat::ShortStat),
            "--numstat" => diff_format = Some(DiffOutputFormat::NumStat),
            "--binary" => show_binary = true,
            "-r" => recursive = true,
            "--root" => root_flag = true,
            "-M" | "--find-renames" => find_renames = true,
            s if parse_color_arg(s)?.is_some() => {
                color_flag = parse_color_arg(s)?;
            }
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            pos => before_dd.push(pos.to_string()),
        }
    }
    let _ = recursive;

    if before_dd.is_empty() {
        return Err("usage: git diff-tree [<options>] <tree-ish> [<tree-ish>] [-- <path>...]".to_string());
    }

    let repo = ops::open_repo(cwd)?;
    let mut revs: Vec<String> = Vec::new();
    let mut raw_paths: Vec<String> = Vec::new();
    let mut parsing_paths = false;

    for raw in &before_dd {
        if !parsing_paths && revs.len() < 2 {
            if resolve_rev_single(&repo, raw)
                .and_then(|o| o.peel_to_tree().map_err(|e| e.to_string()))
                .is_ok()
            {
                revs.push(raw.clone());
                continue;
            }
        }
        if !saw_dd && is_existing_or_tracked_path(&repo, cwd, raw) {
            parsing_paths = true;
            raw_paths.push(raw.clone());
        } else {
            return Err(format!("fatal: ambiguous argument '{}': unknown revision", raw));
        }
    }
    raw_paths.extend(after_dd);

    let mut diff_opts = DiffOptions::new();
    if show_binary {
        diff_opts.show_binary(true);
    }
    if !raw_paths.is_empty() {
        for (_, norm) in normalize_pathspecs(&repo, cwd, &raw_paths)? {
            if !norm.is_empty() {
                diff_opts.pathspec(&norm);
            }
        }
    }

    let format_mode = diff_format.unwrap_or(DiffOutputFormat::Raw);
    let use_color = resolve_color(Some(&repo), config_overrides, "diff", color_flag, opts);
    let stat_width = opts.term_cols.clamp(40, 200) as usize;
    let mut out = String::new();

    match revs.as_slice() {
        [rev1, rev2] => {
            let t1 = resolve_rev_single(&repo, rev1)?
                .peel_to_tree()
                .map_err(|e| format!("'{}' is not a tree-ish: {}", rev1, e))?;
            let t2 = resolve_rev_single(&repo, rev2)?
                .peel_to_tree()
                .map_err(|e| format!("'{}' is not a tree-ish: {}", rev2, e))?;
            let mut diff = repo
                .diff_tree_to_tree(Some(&t1), Some(&t2), Some(&mut diff_opts))
                .map_err(|e| format!("diff-tree failed: {}", e))?;
            if find_renames {
                let mut find_opts = DiffFindOptions::new();
                find_opts.renames(true);
                let _ = diff.find_similar(Some(&mut find_opts));
            }
            out.push_str(&format_diff_output(&diff, format_mode, use_color, stat_width)?);
        }
        [rev1] => {
            let obj = resolve_rev_single(&repo, rev1)?;
            let commit = obj
                .peel_to_commit()
                .map_err(|e| format!("'{}' is not a commit: {}", rev1, e))?;
            if commit.parent_count() == 0 && !root_flag {
                return Ok(CliOutput::ok(String::new()));
            }
            if !no_commit_id {
                out.push_str(&format!("{}\n", commit.id()));
            }
            let parent_tree = if commit.parent_count() > 0 {
                Some(
                    commit
                        .parent(0)
                        .and_then(|p| p.tree())
                        .map_err(|e| format!("failed to load parent tree: {}", e))?,
                )
            } else {
                None
            };
            let commit_tree = commit
                .tree()
                .map_err(|e| format!("failed to load commit tree: {}", e))?;
            let mut diff = repo
                .diff_tree_to_tree(parent_tree.as_ref(), Some(&commit_tree), Some(&mut diff_opts))
                .map_err(|e| format!("diff-tree failed: {}", e))?;
            if find_renames {
                let mut find_opts = DiffFindOptions::new();
                find_opts.renames(true);
                let _ = diff.find_similar(Some(&mut find_opts));
            }
            out.push_str(&format_diff_output(&diff, format_mode, use_color, stat_width)?);
        }
        _ => return Err("usage: git diff-tree [<options>] <tree-ish> [<tree-ish>]".to_string()),
    }

    Ok(CliOutput::ok(out))
}

pub(crate) fn cmd_rev_list(cwd: &Path, args: &[String]) -> Result<CliOutput, String> {
    let mut all_refs = false;
    let mut all_branches = false;
    let mut all_tags = false;
    let mut all_remotes = false;
    let mut limit: Option<usize> = None;
    let mut skip: usize = 0;
    let mut count_only = false;
    let mut left_right = false;
    let mut first_parent = false;
    let mut reverse = false;
    let mut no_merges = false;
    let mut merges_only = false;
    let mut saw_dd = false;
    let mut rev_args: Vec<String> = Vec::new();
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
            "--" => saw_dd = true,
            "--all" => all_refs = true,
            "--branches" => all_branches = true,
            "--tags" => all_tags = true,
            "--remotes" => all_remotes = true,
            "-n" | "--max-count" => {
                i += 1;
                let val = args
                    .get(i)
                    .ok_or_else(|| format!("option `{}' requires a count", arg))?;
                limit = Some(
                    val.parse::<usize>()
                        .map_err(|_| format!("invalid count '{}'", val))?,
                );
            }
            s if s.starts_with("--max-count=") => {
                let val = s.strip_prefix("--max-count=").unwrap_or("");
                limit = Some(
                    val.parse::<usize>()
                        .map_err(|_| format!("invalid count '{}'", val))?,
                );
            }
            s if s.starts_with("-n") && s.len() > 2 => {
                let val = s.strip_prefix("-n").unwrap_or("");
                limit = Some(
                    val.parse::<usize>()
                        .map_err(|_| format!("invalid count '{}'", val))?,
                );
            }
            "--skip" => {
                i += 1;
                let val = args
                    .get(i)
                    .ok_or_else(|| "option `--skip' requires a count".to_string())?;
                skip = val
                    .parse::<usize>()
                    .map_err(|_| format!("invalid skip count '{}'", val))?;
            }
            s if s.starts_with("--skip=") => {
                let val = s.strip_prefix("--skip=").unwrap_or("");
                skip = val
                    .parse::<usize>()
                    .map_err(|_| format!("invalid skip count '{}'", val))?;
            }
            "--count" => count_only = true,
            "--left-right" => left_right = true,
            "--first-parent" => first_parent = true,
            "--reverse" => reverse = true,
            "--no-merges" => no_merges = true,
            "--merges" => merges_only = true,
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            r => rev_args.push(r.to_string()),
        }
        i += 1;
    }

    let repo = ops::open_repo(cwd)?;
    let pathspecs: Vec<String> = if raw_paths.is_empty() {
        Vec::new()
    } else {
        normalize_pathspecs(&repo, cwd, &raw_paths)?
            .into_iter()
            .map(|(_, norm)| norm)
            .collect()
    };

    let mut ranges: Vec<RevRangeSpec> = Vec::new();
    for raw in &rev_args {
        let range = parse_rev_range(raw)
            .ok_or_else(|| format!("fatal: ambiguous argument '{}': unknown revision", raw))?;
        if !can_resolve_range(&repo, &range) {
            return Err(format!(
                "fatal: ambiguous argument '{}': unknown revision",
                raw
            ));
        }
        ranges.push(range);
    }

    if ranges.is_empty() && !all_refs && !all_branches && !all_tags && !all_remotes {
        return Err("usage: git rev-list [<options>] <commit>...".to_string());
    }

    let commit_matches = |commit: &Commit<'_>| -> Result<bool, String> {
        if no_merges && commit.parent_count() > 1 {
            return Ok(false);
        }
        if merges_only && commit.parent_count() <= 1 {
            return Ok(false);
        }
        if !pathspecs.is_empty() {
            let mut diff_opts = DiffOptions::new();
            let diff = diff_commit_against_parent(&repo, commit, &pathspecs, &mut diff_opts)?;
            if diff.deltas().len() == 0 {
                return Ok(false);
            }
        }
        Ok(true)
    };

    let mut symmetric_pair: Option<(String, String)> = None;
    if left_right {
        if let [RevRangeSpec::Symmetric(a, b)] = ranges.as_slice() {
            symmetric_pair = Some((a.clone(), b.clone()));
        }
    }

    let collect_side = |push_spec: &str, hide_spec: &str| -> Result<Vec<Oid>, String> {
        let mut rw = repo.revwalk().map_err(|e| e.to_string())?;
        let mut s = Sort::TIME | Sort::TOPOLOGICAL;
        if reverse {
            s |= Sort::REVERSE;
        }
        rw.set_sorting(s).map_err(|e| e.to_string())?;
        if first_parent {
            rw.simplify_first_parent().map_err(|e| e.to_string())?;
        }
        let push_id = resolve_rev_single(&repo, push_spec)?
            .peel_to_commit()
            .map_err(|e| e.to_string())?
            .id();
        let hide_id = resolve_rev_single(&repo, hide_spec)?
            .peel_to_commit()
            .map_err(|e| e.to_string())?
            .id();
        rw.push(push_id).map_err(|e| e.to_string())?;
        rw.hide(hide_id).map_err(|e| e.to_string())?;

        let mut oids = Vec::new();
        for oid_res in rw {
            let oid = oid_res.map_err(|e| e.to_string())?;
            let commit = repo.find_commit(oid).map_err(|e| e.to_string())?;
            if commit_matches(&commit)? {
                oids.push(oid);
            }
        }
        Ok(oids)
    };

    if left_right {
        if let Some((a, b)) = symmetric_pair {
            let left_oids = collect_side(&a, &b)?;
            let right_oids = collect_side(&b, &a)?;
            if count_only {
                return Ok(CliOutput::ok(format!(
                    "{}\t{}\n",
                    left_oids.len(),
                    right_oids.len()
                )));
            }
            let left_set: HashSet<Oid> = left_oids.into_iter().collect();
            let mut rw = repo.revwalk().map_err(|e| e.to_string())?;
            let mut s = Sort::TIME | Sort::TOPOLOGICAL;
            if reverse {
                s |= Sort::REVERSE;
            }
            rw.set_sorting(s).map_err(|e| e.to_string())?;
            if first_parent {
                rw.simplify_first_parent().map_err(|e| e.to_string())?;
            }
            push_range_to_revwalk(&repo, &mut rw, &RevRangeSpec::Symmetric(a, b))?;
            let mut out = String::new();
            let mut matched_idx = 0usize;
            let mut emitted = 0usize;
            for oid_res in rw {
                if let Some(max) = limit {
                    if emitted >= max {
                        break;
                    }
                }
                let oid = oid_res.map_err(|e| e.to_string())?;
                let commit = repo.find_commit(oid).map_err(|e| e.to_string())?;
                if !commit_matches(&commit)? {
                    continue;
                }
                if matched_idx < skip {
                    matched_idx += 1;
                    continue;
                }
                matched_idx += 1;
                emitted += 1;
                let marker = if left_set.contains(&oid) { '<' } else { '>' };
                out.push_str(&format!("{}{}\n", marker, oid));
            }
            return Ok(CliOutput::ok(out));
        }
    }

    let mut revwalk = repo
        .revwalk()
        .map_err(|e| format!("failed to create revwalk: {}", e))?;
    let mut sort = Sort::TIME | Sort::TOPOLOGICAL;
    if reverse {
        sort |= Sort::REVERSE;
    }
    revwalk
        .set_sorting(sort)
        .map_err(|e| format!("failed to set sorting: {}", e))?;
    if first_parent {
        revwalk
            .simplify_first_parent()
            .map_err(|e| format!("failed to set first-parent: {}", e))?;
    }

    if all_refs {
        revwalk.push_glob("*").map_err(|e| e.to_string())?;
    }
    if all_branches {
        revwalk
            .push_glob("refs/heads/*")
            .map_err(|e| e.to_string())?;
    }
    if all_tags {
        revwalk
            .push_glob("refs/tags/*")
            .map_err(|e| e.to_string())?;
    }
    if all_remotes {
        revwalk
            .push_glob("refs/remotes/*")
            .map_err(|e| e.to_string())?;
    }
    for range in &ranges {
        push_range_to_revwalk(&repo, &mut revwalk, range)?;
    }

    let mut matched_idx = 0usize;
    let mut emitted = 0usize;
    let mut out = String::new();
    for oid_res in revwalk {
        if let Some(max) = limit {
            if emitted >= max {
                break;
            }
        }
        let oid = oid_res.map_err(|e| format!("revwalk error: {}", e))?;
        let commit = repo
            .find_commit(oid)
            .map_err(|e| format!("failed to find commit {}: {}", oid, e))?;
        if !commit_matches(&commit)? {
            continue;
        }
        if matched_idx < skip {
            matched_idx += 1;
            continue;
        }
        matched_idx += 1;
        emitted += 1;
        if !count_only {
            out.push_str(&format!("{}\n", oid));
        }
    }

    if count_only {
        Ok(CliOutput::ok(format!("{}\n", emitted)))
    } else {
        Ok(CliOutput::ok(out))
    }
}

pub(crate) fn cmd_merge_base(cwd: &Path, args: &[String]) -> Result<CliOutput, String> {
    let mut is_ancestor = false;
    let mut positional: Vec<String> = Vec::new();
    for arg in args {
        match arg.as_str() {
            "--is-ancestor" => is_ancestor = true,
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            p => positional.push(p.to_string()),
        }
    }

    if positional.len() != 2 {
        return Err("usage: git merge-base [--is-ancestor] <commit> <commit>".to_string());
    }

    let repo = ops::open_repo(cwd)?;
    let a_id = resolve_rev_single(&repo, &positional[0])?
        .peel_to_commit()
        .map_err(|e| format!("fatal: Not a valid commit name {}: {}", positional[0], e))?
        .id();
    let b_id = resolve_rev_single(&repo, &positional[1])?
        .peel_to_commit()
        .map_err(|e| format!("fatal: Not a valid commit name {}: {}", positional[1], e))?
        .id();

    if is_ancestor {
        let ancestor = a_id == b_id || repo.graph_descendant_of(b_id, a_id).unwrap_or(false);
        return Ok(CliOutput {
            exit_code: if ancestor { 0 } else { 1 },
            stdout: String::new(),
            stderr: String::new(),
            wants_pager: false,
        });
    }

    match repo.merge_base(a_id, b_id) {
        Ok(oid) => Ok(CliOutput::ok(format!("{}\n", oid))),
        Err(_) => Ok(CliOutput {
            exit_code: 1,
            stdout: String::new(),
            stderr: String::new(),
            wants_pager: false,
        }),
    }
}

pub(crate) fn cmd_cat_file(cwd: &Path, args: &[String]) -> Result<CliOutput, String> {
    #[derive(Clone, Copy)]
    enum Mode {
        Exists,
        Type,
        Size,
        Pretty,
    }
    let mut mode: Option<Mode> = None;
    let mut target: Option<String> = None;

    for arg in args {
        match arg.as_str() {
            "-e" => mode = Some(Mode::Exists),
            "-t" => mode = Some(Mode::Type),
            "-s" => mode = Some(Mode::Size),
            "-p" => mode = Some(Mode::Pretty),
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            t => target = Some(t.to_string()),
        }
    }

    let mode = mode.ok_or_else(|| "usage: git cat-file (-e | -t | -s | -p) <object>".to_string())?;
    let spec = target.ok_or_else(|| "usage: git cat-file (-e | -t | -s | -p) <object>".to_string())?;
    let repo = ops::open_repo(cwd)?;

    if matches!(mode, Mode::Exists) {
        let exists = resolve_rev_single(&repo, &spec).is_ok();
        return Ok(CliOutput {
            exit_code: if exists { 0 } else { 1 },
            stdout: String::new(),
            stderr: String::new(),
            wants_pager: false,
        });
    }

    let obj = resolve_rev_single(&repo, &spec)?;
    match mode {
        Mode::Exists => unreachable!(),
        Mode::Type => {
            let kind = obj
                .kind()
                .map(|k| k.to_string())
                .unwrap_or_else(|| "unknown".to_string());
            Ok(CliOutput::ok(format!("{}\n", kind)))
        }
        Mode::Size => {
            let size = if let Some(blob) = obj.as_blob() {
                blob.size()
            } else {
                let odb = repo
                    .odb()
                    .map_err(|e| format!("failed to open odb: {}", e))?;
                odb.read_header(obj.id())
                    .map(|(sz, _)| sz)
                    .map_err(|e| format!("failed to read object size: {}", e))?
            };
            Ok(CliOutput::ok(format!("{}\n", size)))
        }
        Mode::Pretty => match obj.kind() {
            Some(ObjectType::Blob) => {
                let content = obj
                    .as_blob()
                    .map(|b| String::from_utf8_lossy(b.content()).into_owned())
                    .unwrap_or_default();
                Ok(CliOutput::ok(content))
            }
            Some(ObjectType::Tree) => {
                let mut out = String::new();
                if let Some(tree) = obj.as_tree() {
                    for entry in tree.iter() {
                        let kind = entry
                            .kind()
                            .map(|k| k.to_string())
                            .unwrap_or_else(|| "blob".to_string());
                        let name = entry.name().unwrap_or("");
                        out.push_str(&format!(
                            "{:06o} {} {}\t{}\n",
                            entry.filemode(),
                            kind,
                            entry.id(),
                            name
                        ));
                    }
                }
                Ok(CliOutput::ok(out))
            }
            Some(ObjectType::Commit) | Some(ObjectType::Tag) => {
                let odb = repo
                    .odb()
                    .map_err(|e| format!("failed to open odb: {}", e))?;
                let raw = odb
                    .read(obj.id())
                    .map_err(|e| format!("failed to read object '{}': {}", spec, e))?;
                Ok(CliOutput::ok(
                    String::from_utf8_lossy(raw.data()).into_owned(),
                ))
            }
            other => Err(format!("unsupported object type {:?} for '{}'", other, spec)),
        },
    }
}

fn path_matches_specs(path: &str, specs: &[String]) -> Result<bool, String> {
    if specs.is_empty() {
        return Ok(true);
    }
    for spec in specs {
        if spec.is_empty() || path == spec || path.starts_with(&format!("{}/", spec)) {
            return Ok(true);
        }
        if spec.contains('*') || spec.contains('?') || spec.contains('[') {
            let ps = Pathspec::new([spec.as_str()])
                .map_err(|e| format!("invalid pathspec '{}': {}", spec, e))?;
            if ps.matches_path(Path::new(path), PathspecFlags::DEFAULT) {
                return Ok(true);
            }
        }
    }
    Ok(false)
}

pub(crate) fn cmd_ls_files(cwd: &Path, args: &[String]) -> Result<CliOutput, String> {
    let mut cached = false;
    let mut others = false;
    let mut modified = false;
    let mut deleted = false;
    let mut exclude_standard = false;
    let mut saw_dd = false;
    let mut raw_paths: Vec<String> = Vec::new();

    for arg in args {
        if saw_dd {
            raw_paths.push(arg.clone());
            continue;
        }
        match arg.as_str() {
            "--" => saw_dd = true,
            "-c" | "--cached" => cached = true,
            "-o" | "--others" => others = true,
            "-m" | "--modified" => modified = true,
            "-d" | "--deleted" => deleted = true,
            "--exclude-standard" => exclude_standard = true,
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            p => raw_paths.push(p.to_string()),
        }
    }

    if !cached && !others && !modified && !deleted {
        cached = true;
    }

    let repo = ops::open_repo(cwd)?;
    let pathspecs: Vec<String> = if raw_paths.is_empty() {
        Vec::new()
    } else {
        normalize_pathspecs(&repo, cwd, &raw_paths)?
            .into_iter()
            .map(|(_, norm)| norm)
            .collect()
    };

    let mut out_paths: BTreeSet<String> = BTreeSet::new();

    if cached {
        let index = repo
            .index()
            .map_err(|e| format!("failed to open index: {}", e))?;
        for entry in index.iter() {
            let p = String::from_utf8_lossy(&entry.path).into_owned();
            if !p.is_empty() && path_matches_specs(&p, &pathspecs)? {
                out_paths.insert(p);
            }
        }
    }

    if others || modified || deleted {
        let mut opts = StatusOptions::new();
        opts.include_untracked(others)
            .recurse_untracked_dirs(others)
            .include_ignored(others && !exclude_standard);
        for spec in &pathspecs {
            if !spec.is_empty() {
                opts.pathspec(spec);
            }
        }
        let statuses = repo
            .statuses(Some(&mut opts))
            .map_err(|e| format!("failed to read statuses: {}", e))?;
        for entry in statuses.iter() {
            let st = entry.status();
            let Some(p) = entry.path().ok() else {
                continue;
            };
            let include = (others
                && (st.contains(Status::WT_NEW)
                    || (!exclude_standard && st.contains(Status::IGNORED))))
                || (modified
                    && (st.contains(Status::WT_MODIFIED) || st.contains(Status::WT_TYPECHANGE)))
                || (deleted && st.contains(Status::WT_DELETED));
            if include && path_matches_specs(p, &pathspecs)? {
                out_paths.insert(p.to_string());
            }
        }
    }

    let mut out = String::new();
    for p in out_paths {
        out.push_str(&p);
        out.push('\n');
    }
    Ok(CliOutput::ok(out))
}

pub(crate) fn cmd_ls_tree(cwd: &Path, args: &[String]) -> Result<CliOutput, String> {
    let mut recursive = false;
    let mut dirs_only = false;
    let mut name_only = false;
    let mut full_tree = false;
    let mut saw_dd = false;
    let mut before_dd: Vec<String> = Vec::new();
    let mut after_dd: Vec<String> = Vec::new();

    for arg in args {
        if saw_dd {
            after_dd.push(arg.clone());
            continue;
        }
        match arg.as_str() {
            "--" => saw_dd = true,
            "-r" => recursive = true,
            "-d" => dirs_only = true,
            "--name-only" => name_only = true,
            "--full-tree" => full_tree = true,
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            p => before_dd.push(p.to_string()),
        }
    }
    let _ = full_tree;

    let tree_spec = before_dd
        .first()
        .ok_or_else(|| "usage: git ls-tree [<options>] <tree-ish> [<path>...]".to_string())?;

    let repo = ops::open_repo(cwd)?;
    let obj = resolve_rev_single(&repo, tree_spec)?;
    let tree = obj
        .peel_to_tree()
        .map_err(|e| format!("fatal: '{}' is not a tree object: {}", tree_spec, e))?;

    let mut raw_paths: Vec<String> = before_dd[1..].to_vec();
    raw_paths.extend(after_dd);
    let pathspecs: Vec<String> = if raw_paths.is_empty() {
        Vec::new()
    } else {
        normalize_pathspecs(&repo, cwd, &raw_paths)?
            .into_iter()
            .map(|(_, norm)| norm)
            .collect()
    };

    let mut out = String::new();
    let format_entry = |mode: i32, kind: Option<ObjectType>, id: Oid, path: &str, out: &mut String| {
        if name_only {
            out.push_str(&format!("{}\n", path));
        } else {
            let kind_str = kind
                .map(|k| k.to_string())
                .unwrap_or_else(|| "blob".to_string());
            out.push_str(&format!("{:06o} {} {}\t{}\n", mode, kind_str, id, path));
        }
    };

    if recursive {
        let mut walk_err: Option<String> = None;
        tree.walk(TreeWalkMode::PreOrder, |root, entry| {
            let is_tree = entry.kind() == Some(ObjectType::Tree);
            if dirs_only && !is_tree {
                return TreeWalkResult::Ok;
            }
            if !dirs_only && is_tree {
                return TreeWalkResult::Ok;
            }
            let name = entry.name().unwrap_or("");
            let full_path = if root.is_empty() {
                name.to_string()
            } else {
                format!("{}{}", root, name)
            };
            match path_matches_specs(&full_path, &pathspecs) {
                Ok(true) => format_entry(entry.filemode(), entry.kind(), entry.id(), &full_path, &mut out),
                Ok(false) => {}
                Err(e) => {
                    walk_err = Some(e);
                    return TreeWalkResult::Abort;
                }
            }
            TreeWalkResult::Ok
        })
        .map_err(|e| format!("failed to walk tree: {}", e))?;
        if let Some(e) = walk_err {
            return Err(e);
        }
    } else if pathspecs.is_empty() {
        for entry in tree.iter() {
            if dirs_only && entry.kind() != Some(ObjectType::Tree) {
                continue;
            }
            let name = entry.name().unwrap_or("");
            format_entry(entry.filemode(), entry.kind(), entry.id(), name, &mut out);
        }
    } else {
        for entry in tree.iter() {
            if dirs_only && entry.kind() != Some(ObjectType::Tree) {
                continue;
            }
            let name = entry.name().unwrap_or("");
            if path_matches_specs(name, &pathspecs)? {
                format_entry(entry.filemode(), entry.kind(), entry.id(), name, &mut out);
            }
        }
        for spec in &pathspecs {
            if spec.contains('/') {
                if let Ok(entry) = tree.get_path(Path::new(spec)) {
                    if !dirs_only || entry.kind() == Some(ObjectType::Tree) {
                        format_entry(entry.filemode(), entry.kind(), entry.id(), spec, &mut out);
                    }
                }
            }
        }
    }

    Ok(CliOutput::ok(out))
}

pub(crate) fn is_dangerous_git_config_key(key: &str) -> bool {
    let normalized = key.trim().to_ascii_lowercase();
    if normalized.is_empty() {
        return false;
    }

    const EXACT_KEYS: &[&str] = &[
        "core.hookspath",
        "core.pager",
        "core.editor",
        "core.sshcommand",
        "core.fsmonitor",
        "core.gitproxy",
        "core.askpass",
        "core.attributesfile",
        "core.excludesfile",
        "core.alternaterefscommand",
        "core.worktree",
        "core.bare",
        "core.filemode",
        "sequence.editor",
        "diff.external",
        "protocol.allow",
        "http.proxy",
        "http.sslcainfo",
        "http.sslverify",
        "http.cookiefile",
        "http.extraheader",
        "gpg.program",
        "web.browser",
    ];
    if EXACT_KEYS.contains(&normalized.as_str()) {
        return true;
    }

    const PREFIX_FAMILIES: &[&str] = &[
        "credential.",
        "alias.",
        "filter.",
        "mergetool.",
        "difftool.",
        "include.",
        "includeif.",
        "sendemail.",
        "uploadpack.",
        "receive.",
        "browser.",
        "man.",
        "pager.",
    ];
    if PREFIX_FAMILIES.iter().any(|p| normalized.starts_with(p)) {
        return true;
    }

    if let (Some(first_dot), Some(last_dot)) = (normalized.find('.'), normalized.rfind('.')) {
        if first_dot < last_dot {
            let section = &normalized[..first_dot];
            let variable = &normalized[last_dot + 1..];
            match (section, variable) {
                ("diff", "command" | "textconv") => return true,
                ("merge", "driver") => return true,
                ("url", "insteadof" | "pushinsteadof") => return true,
                ("protocol", "allow") => return true,
                ("http", "proxy" | "sslcainfo" | "sslverify" | "cookiefile" | "extraheader") => {
                    return true;
                }
                ("gpg", "program") => return true,
                _ => {}
            }
        }
    }

    false
}

pub(crate) fn is_safe_ephemeral_pager_override(key: &str, value: &str) -> bool {
    let norm_key = key.trim().to_ascii_lowercase();
    if norm_key != "core.pager" && !norm_key.starts_with("pager.") {
        return false;
    }
    let norm_val = value.trim().to_ascii_lowercase();
    matches!(
        norm_val.as_str(),
        "" | "cat" | "less" | "more" | "false" | "true" | "0" | "1" | "no" | "yes" | "off" | "on"
    )
}

pub(crate) fn cmd_config(cwd: &Path, args: &[String]) -> Result<CliOutput, String> {
    let mut mode_get = false;
    let mut mode_unset = false;
    let mut mode_list = false;
    let mut scope_local = false;
    let mut scope_global = false;
    let mut as_bool = false;
    let mut default_val: Option<String> = None;
    let mut positional: Vec<String> = Vec::new();

    let mut i = 0;
    while i < args.len() {
        let arg = &args[i];
        match arg.as_str() {
            "--get" => mode_get = true,
            "--unset" => mode_unset = true,
            "-l" | "--list" => mode_list = true,
            "--local" => scope_local = true,
            "--global" => scope_global = true,
            "--system" => {}
            "--bool" => as_bool = true,
            "--default" => {
                i += 1;
                let val = args
                    .get(i)
                    .ok_or_else(|| "option `--default' requires a value".to_string())?;
                default_val = Some(val.clone());
            }
            s if s.starts_with("--default=") => {
                default_val = Some(s.strip_prefix("--default=").unwrap_or("").to_string());
            }
            s if s.starts_with('-') => {
                return Ok(CliOutput::err(
                    129,
                    format!("error: unknown option '{}'\n", s),
                ))
            }
            p => positional.push(p.to_string()),
        }
        i += 1;
    }
    if scope_global && scope_local {
        return Err("error: cannot use both --local and --global".to_string());
    }

    if scope_global {
        if mode_list {
            return Ok(CliOutput::ok(String::new()));
        }

        if mode_get || positional.len() == 1 {
            if positional.len() > 1 {
                return Err(
                    "error: value-pattern is not supported by git config --get".to_string()
                );
            }
            let _key = positional
                .first()
                .ok_or_else(|| "usage: git config --get <name>".to_string())?;
            if let Some(def) = default_val {
                return Ok(CliOutput::ok(format!("{}\n", def)));
            }
            return Err(
                "error: global git config is not available in this environment; use --local"
                    .to_string(),
            );
        }

        if mode_unset || positional.len() == 2 {
            return Err(
                "error: global git config is not available in this environment; use --local"
                    .to_string(),
            );
        }

        return Err("usage: git config [--get | --unset | --list] <name> [<value>]".to_string());
    }

    let repo = ops::open_repo(cwd)?;

    let open_cfg = |writable: bool| -> Result<Config, String> {
        if scope_local || writable {
            let local_path = repo.path().join("config");
            Config::open(&local_path).map_err(|e| {
                format!(
                    "failed to open local config '{}': {}",
                    local_path.display(),
                    e
                )
            })
        } else {
            repo.config()
                .map_err(|e| format!("failed to open config: {}", e))
        }
    };

    if mode_list {
        let cfg = open_cfg(false)?;
        let mut entries = cfg
            .entries(None)
            .map_err(|e| format!("failed to iterate config: {}", e))?;
        let mut rows: BTreeMap<String, String> = BTreeMap::new();
        while let Some(item) = entries.next() {
            if let Ok(entry) = item {
                if let (Ok(k), Ok(v)) = (entry.name(), entry.value()) {
                    rows.insert(k.to_string(), v.to_string());
                }
            }
        }
        let mut out = String::new();
        for (k, v) in rows {
            out.push_str(&format!("{}={}\n", k, v));
        }
        return Ok(CliOutput::ok(out));
    }

    if mode_unset {
        if positional.len() != 1 {
            return Err("usage: git config --unset <name>".to_string());
        }
        let key = &positional[0];
        if is_dangerous_git_config_key(key) {
            return Err(format!(
                "error: modifying security-sensitive git config key '{}' is prohibited in VibeArbor",
                key
            ));
        }
        let mut cfg = open_cfg(true)?;
        if cfg.remove(key).is_err() {
            return Ok(CliOutput {
                exit_code: 5,
                stdout: String::new(),
                stderr: String::new(),
                wants_pager: false,
            });
        }
        return Ok(CliOutput::ok(String::new()));
    }

    if mode_get || positional.len() == 1 {
        if positional.len() > 1 {
            return Err("error: value-pattern is not supported by git config --get".to_string());
        }
        let key = positional
            .first()
            .ok_or_else(|| "usage: git config --get <name>".to_string())?;
        let cfg = open_cfg(false)?;
        if as_bool {
            if let Ok(b) = cfg.get_bool(key) {
                return Ok(CliOutput::ok(format!("{}\n", b)));
            }
        } else if let Ok(v) = cfg.get_string(key) {
            return Ok(CliOutput::ok(format!("{}\n", v)));
        }
        return if let Some(def) = default_val {
            Ok(CliOutput::ok(format!("{}\n", def)))
        } else {
            Ok(CliOutput {
                exit_code: 1,
                stdout: String::new(),
                stderr: String::new(),
                wants_pager: false,
            })
        };
    }

    if positional.len() == 2 {
        let key = &positional[0];
        if is_dangerous_git_config_key(key) {
            return Err(format!(
                "error: modifying security-sensitive git config key '{}' is prohibited in VibeArbor",
                key
            ));
        }
        let mut cfg = open_cfg(true)?;
        cfg.set_str(key, &positional[1])
            .map_err(|e| format!("failed to set config '{}': {}", key, e))?;
        return Ok(CliOutput::ok(String::new()));
    }

    Err("usage: git config [--get | --unset | --list] <name> [<value>]".to_string())
}

pub(crate) fn cmd_symbolic_ref(cwd: &Path, args: &[String]) -> Result<CliOutput, String> {
    let mut short = false;
    let mut quiet = false;
    let mut positional: Vec<String> = Vec::new();

    for arg in args {
        match arg.as_str() {
            "--short" => short = true,
            "-q" | "--quiet" => quiet = true,
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            p => positional.push(p.to_string()),
        }
    }

    if positional.is_empty() || positional.len() > 2 {
        return Err("usage: git symbolic-ref [--short] [-q] <name> [<ref>]".to_string());
    }

    let repo = ops::open_repo(cwd)?;
    let name = &positional[0];

    if let Some(target_ref) = positional.get(1) {
        repo.reference_symbolic(name, target_ref, true, "symbolic-ref")
            .map_err(|e| format!("failed to set symbolic ref '{}': {}", name, e))?;
        return Ok(CliOutput::ok(String::new()));
    }

    let reference = match repo.find_reference(name) {
        Ok(r) => r,
        Err(e) => {
            if quiet {
                return Ok(CliOutput {
                    exit_code: 1,
                    stdout: String::new(),
                    stderr: String::new(),
                    wants_pager: false,
                });
            }
            return Err(format!("fatal: ref {} is not a symbolic ref ({})", name, e));
        }
    };

    let Some(target) = reference.symbolic_target().ok().flatten() else {
        if quiet {
            return Ok(CliOutput {
                exit_code: 1,
                stdout: String::new(),
                stderr: String::new(),
                wants_pager: false,
            });
        }
        return Err(format!("fatal: ref {} is not a symbolic ref", name));
    };

    let display = if short {
        target
            .strip_prefix("refs/heads/")
            .or_else(|| target.strip_prefix("refs/remotes/"))
            .or_else(|| target.strip_prefix("refs/tags/"))
            .unwrap_or(target)
    } else {
        target
    };
    Ok(CliOutput::ok(format!("{}\n", display)))
}

pub(crate) fn cmd_write_tree(cwd: &Path, args: &[String]) -> Result<CliOutput, String> {
    for arg in args {
        if arg.starts_with('-') {
            return Err(format!("unknown option '{}'", arg));
        }
    }
    let repo = ops::open_repo(cwd)?;
    let mut index = repo
        .index()
        .map_err(|e| format!("failed to open index: {}", e))?;
    let oid = index
        .write_tree()
        .map_err(|e| format!("failed to write tree: {}", e))?;
    Ok(CliOutput::ok(format!("{}\n", oid)))
}

pub(crate) fn cmd_read_tree(cwd: &Path, args: &[String]) -> Result<CliOutput, String> {
    let mut empty = false;
    let mut target: Option<String> = None;

    for arg in args {
        match arg.as_str() {
            "--empty" => empty = true,
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            t => {
                if target.is_some() {
                    return Err("usage: git read-tree [--empty | <tree-ish>]".to_string());
                }
                target = Some(t.to_string());
            }
        }
    }
    if empty && target.is_some() {
        return Err("usage: git read-tree [--empty | <tree-ish>]".to_string());
    }

    let repo = ops::open_repo(cwd)?;
    let mut index = repo
        .index()
        .map_err(|e| format!("failed to open index: {}", e))?;

    if empty {
        index
            .clear()
            .map_err(|e| format!("failed to clear index: {}", e))?;
    } else {
        let spec = target.ok_or_else(|| "usage: git read-tree [--empty | <tree-ish>]".to_string())?;
        let obj = resolve_rev_single(&repo, &spec)?;
        let tree = obj
            .peel_to_tree()
            .map_err(|e| format!("fatal: '{}' is not a valid tree: {}", spec, e))?;
        index
            .read_tree(&tree)
            .map_err(|e| format!("failed to read tree '{}': {}", spec, e))?;
    }

    index
        .write()
        .map_err(|e| format!("failed to write index: {}", e))?;
    Ok(CliOutput::ok(String::new()))
}

pub(crate) fn cmd_commit_tree(
    cwd: &Path,
    args: &[String],
    config_overrides: &HashMap<String, String>,
) -> Result<CliOutput, String> {
    let mut tree_spec: Option<String> = None;
    let mut parent_specs: Vec<String> = Vec::new();
    let mut messages: Vec<String> = Vec::new();

    let mut i = 0;
    while i < args.len() {
        let arg = &args[i];
        match arg.as_str() {
            "-p" => {
                i += 1;
                let p = args
                    .get(i)
                    .ok_or_else(|| "option `-p' requires a parent commit".to_string())?;
                parent_specs.push(p.clone());
            }
            s if s.starts_with("-p") && s.len() > 2 => {
                parent_specs.push(s.strip_prefix("-p").unwrap_or("").to_string());
            }
            "-m" => {
                i += 1;
                let m = args
                    .get(i)
                    .ok_or_else(|| "option `-m' requires a message".to_string())?;
                messages.push(m.clone());
            }
            s if s.starts_with("-m") && s.len() > 2 => {
                messages.push(s.strip_prefix("-m").unwrap_or("").to_string());
            }
            s if s.starts_with('-') => return Err(format!("unknown option '{}'", s)),
            t => {
                if tree_spec.is_some() {
                    return Err("usage: git commit-tree <tree> [-p <parent>...] [-m <message>]".to_string());
                }
                tree_spec = Some(t.to_string());
            }
        }
        i += 1;
    }

    let tree_spec = tree_spec
        .ok_or_else(|| "usage: git commit-tree <tree> [-p <parent>...] [-m <message>]".to_string())?;
    let msg = if messages.is_empty() {
        return Err("usage: git commit-tree <tree> [-p <parent>...] -m <message>".to_string());
    } else {
        messages.join("\n\n")
    };

    let repo = ops::open_repo(cwd)?;
    let tree = resolve_rev_single(&repo, &tree_spec)?
        .peel_to_tree()
        .map_err(|e| format!("fatal: '{}' is not a valid tree: {}", tree_spec, e))?;

    let mut parents = Vec::with_capacity(parent_specs.len());
    for p in &parent_specs {
        let c = resolve_rev_single(&repo, p)?
            .peel_to_commit()
            .map_err(|e| format!("fatal: '{}' is not a valid commit: {}", p, e))?;
        parents.push(c);
    }
    let parent_refs: Vec<&Commit<'_>> = parents.iter().collect();
    let sig = default_signature(&repo, config_overrides)?;
    let oid = repo
        .commit(None, &sig, &sig, &msg, &tree, &parent_refs)
        .map_err(|e| format!("failed to commit tree: {}", e))?;
    Ok(CliOutput::ok(format!("{}\n", oid)))
}
