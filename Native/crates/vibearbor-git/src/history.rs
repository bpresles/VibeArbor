use crate::models::{
    GitCommitDetail, GitCommitNode, GitCommitPage, GitRefBadge, GitRefItem, GitRefKind,
    GitRefsSnapshot,
};
use crate::ops;
use git2::{Commit, DiffFindOptions, DiffOptions, Oid, ReferenceType, Repository, Sort};
use std::collections::HashMap;

const DETAIL_MAX_FILES: usize = 200;
const DETAIL_MAX_PATCH_BYTES: usize = 256 * 1024;
const MAX_GRAPH_LIMIT: usize = 500;

fn short_oid(oid: Oid) -> String {
    let hex = oid.to_string();
    hex[..hex.len().min(7)].to_string()
}

fn split_subject_and_body(raw_msg: &str) -> (String, String) {
    let trimmed = raw_msg.trim_end_matches(['\r', '\n']);
    match trimmed.split_once('\n') {
        Some((first, rest)) => (
            first.trim_end_matches('\r').to_string(),
            rest.trim().to_string(),
        ),
        None => (trimmed.trim_end_matches('\r').to_string(), String::new()),
    }
}

fn kind_sort_rank(kind: GitRefKind) -> u8 {
    match kind {
        GitRefKind::Head => 0,
        GitRefKind::LocalBranch => 1,
        GitRefKind::RemoteBranch => 2,
        GitRefKind::Tag => 3,
    }
}

fn extract_remote_name(short_remote_branch: &str, known_remotes: &[String]) -> Option<String> {
    let mut best_match: Option<&str> = None;
    for remote in known_remotes {
        let prefix = format!("{}/", remote);
        if short_remote_branch.starts_with(&prefix)
            && best_match.map_or(true, |current| remote.len() > current.len())
        {
            best_match = Some(remote.as_str());
        }
    }
    if let Some(best) = best_match {
        return Some(best.to_string());
    }
    short_remote_branch
        .split_once('/')
        .map(|(remote, _)| remote.to_string())
}

pub fn list_refs(repo: &Repository) -> Result<GitRefsSnapshot, String> {
    let (head_branch_raw, head_oid, is_detached) = ops::head_info(repo);
    let head_branch = if is_detached {
        None
    } else if head_oid.is_none() && head_branch_raw == "HEAD" {
        None
    } else {
        Some(head_branch_raw)
    };

    let head_full_name = if !is_detached {
        repo.head()
            .ok()
            .and_then(|h| h.name().ok().map(ToOwned::to_owned))
    } else {
        None
    };

    let known_remotes: Vec<String> = repo
        .remotes()
        .map(|arr| {
            arr.iter()
                .flatten()
                .flatten()
                .map(ToOwned::to_owned)
                .collect()
        })
        .unwrap_or_default();

    let refs_iter = repo
        .references()
        .map_err(|e| format!("failed to list references: {}", e))?;

    let mut refs = Vec::new();
    for ref_res in refs_iter {
        let reference = match ref_res {
            Ok(r) => r,
            Err(_) => continue,
        };
        let Ok(full_name) = reference.name().map(ToOwned::to_owned) else {
            continue;
        };

        if let Some(short) = full_name.strip_prefix("refs/heads/") {
            let Some(oid) = reference
                .peel_to_commit()
                .ok()
                .map(|c| c.id())
                .or_else(|| reference.target())
            else {
                continue;
            };
            let is_current = !is_detached && head_full_name.as_deref() == Some(full_name.as_str());
            refs.push(GitRefItem {
                name: short.to_string(),
                full_name,
                kind: GitRefKind::LocalBranch,
                target_oid: oid.to_string(),
                short_oid: short_oid(oid),
                is_current,
                remote_name: None,
            });
        } else if let Some(short) = full_name.strip_prefix("refs/remotes/") {
            if reference.kind() == Some(ReferenceType::Symbolic) || short.ends_with("/HEAD") {
                continue;
            }
            let Some(oid) = reference
                .peel_to_commit()
                .ok()
                .map(|c| c.id())
                .or_else(|| reference.target())
            else {
                continue;
            };
            let remote_name = extract_remote_name(short, &known_remotes);
            refs.push(GitRefItem {
                name: short.to_string(),
                full_name,
                kind: GitRefKind::RemoteBranch,
                target_oid: oid.to_string(),
                short_oid: short_oid(oid),
                is_current: false,
                remote_name,
            });
        } else if let Some(short) = full_name.strip_prefix("refs/tags/") {
            let Some(oid) = reference
                .peel_to_commit()
                .ok()
                .map(|c| c.id())
                .or_else(|| reference.target())
            else {
                continue;
            };
            refs.push(GitRefItem {
                name: short.to_string(),
                full_name,
                kind: GitRefKind::Tag,
                target_oid: oid.to_string(),
                short_oid: short_oid(oid),
                is_current: false,
                remote_name: None,
            });
        }
    }

    refs.sort_by(|a, b| {
        b.is_current
            .cmp(&a.is_current)
            .then_with(|| kind_sort_rank(a.kind).cmp(&kind_sort_rank(b.kind)))
            .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
            .then_with(|| a.name.cmp(&b.name))
            .then_with(|| a.full_name.cmp(&b.full_name))
    });

    Ok(GitRefsSnapshot {
        head_oid,
        head_branch,
        is_detached,
        refs,
    })
}

fn build_badges_by_oid(snapshot: &GitRefsSnapshot) -> HashMap<Oid, Vec<GitRefBadge>> {
    let mut map: HashMap<Oid, Vec<GitRefBadge>> = HashMap::new();

    if snapshot.is_detached {
        if let Some(ref head_hex) = snapshot.head_oid {
            if let Ok(head_oid) = Oid::from_str(head_hex) {
                map.entry(head_oid).or_default().push(GitRefBadge {
                    name: "HEAD".to_string(),
                    full_name: "HEAD".to_string(),
                    kind: GitRefKind::Head,
                    is_current: true,
                });
            }
        }
    }

    for item in &snapshot.refs {
        let Ok(oid) = Oid::from_str(&item.target_oid) else {
            continue;
        };
        map.entry(oid).or_default().push(GitRefBadge {
            name: item.name.clone(),
            full_name: item.full_name.clone(),
            kind: item.kind,
            is_current: item.is_current,
        });
    }

    for badges in map.values_mut() {
        badges.sort_by(|a, b| {
            let head_first = |badge: &GitRefBadge| -> u8 {
                if badge.kind == GitRefKind::Head {
                    0
                } else if badge.is_current {
                    1
                } else {
                    2
                }
            };
            head_first(a)
                .cmp(&head_first(b))
                .then_with(|| kind_sort_rank(a.kind).cmp(&kind_sort_rank(b.kind)))
                .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
                .then_with(|| a.name.cmp(&b.name))
                .then_with(|| a.full_name.cmp(&b.full_name))
        });
    }

    map
}

fn commit_to_node(commit: &Commit<'_>, badges_by_oid: &HashMap<Oid, Vec<GitRefBadge>>) -> GitCommitNode {
    let oid = commit.id();
    let raw_msg = match commit.message() {
        Ok(m) => m.to_string(),
        Err(_) => String::from_utf8_lossy(commit.message_bytes()).into_owned(),
    };
    let (subject, body) = split_subject_and_body(&raw_msg);

    let author = commit.author();
    let committer = commit.committer();
    let author_name = String::from_utf8_lossy(author.name_bytes()).into_owned();
    let author_email = String::from_utf8_lossy(author.email_bytes()).into_owned();

    GitCommitNode {
        oid: oid.to_string(),
        short_oid: short_oid(oid),
        parent_oids: commit.parent_ids().map(|p| p.to_string()).collect(),
        subject,
        body,
        author_name,
        author_email,
        author_timestamp: author.when().seconds(),
        committer_timestamp: committer.when().seconds(),
        refs: badges_by_oid.get(&oid).cloned().unwrap_or_default(),
    }
}

pub fn log_graph(
    repo: &Repository,
    ref_filter: Option<&str>,
    all_refs: bool,
    sort_mode: u8,
    skip: usize,
    limit: usize,
) -> Result<GitCommitPage, String> {
    let limit = limit.clamp(1, MAX_GRAPH_LIMIT);
    let refs_snapshot = list_refs(repo)?;
    let head_oid = refs_snapshot.head_oid.clone();
    let normalized_filter = ref_filter.map(str::trim).filter(|s| !s.is_empty());

    if normalized_filter.is_none() && !all_refs && head_oid.is_none() {
        return Ok(GitCommitPage {
            commits: Vec::new(),
            has_more: false,
            next_skip: 0,
            head_oid: None,
        });
    }

    let badges_by_oid = build_badges_by_oid(&refs_snapshot);

    let mut revwalk = repo
        .revwalk()
        .map_err(|e| format!("failed to create revwalk: {}", e))?;

    match sort_mode {
        0 => revwalk
            .set_sorting(Sort::TIME)
            .map_err(|e| format!("failed to set revwalk sorting: {}", e))?,
        1 => revwalk
            .set_sorting(Sort::TOPOLOGICAL | Sort::TIME)
            .map_err(|e| format!("failed to set revwalk sorting: {}", e))?,
        2 => {
            revwalk
                .set_sorting(Sort::TOPOLOGICAL | Sort::TIME)
                .map_err(|e| format!("failed to set revwalk sorting: {}", e))?;
            revwalk
                .simplify_first_parent()
                .map_err(|e| format!("failed to enable first-parent simplification: {}", e))?;
        }
        _ => return Err(format!("invalid sort_mode: {}", sort_mode)),
    }

    if let Some(rf) = normalized_filter {
        let obj = repo
            .revparse_single(rf)
            .map_err(|e| format!("failed to resolve ref '{}': {}", rf, e))?;
        let commit = obj
            .peel_to_commit()
            .map_err(|e| format!("ref '{}' does not point to a commit: {}", rf, e))?;
        revwalk
            .push(commit.id())
            .map_err(|e| format!("failed to push commit {}: {}", commit.id(), e))?;
    } else if all_refs {
        revwalk
            .push_glob("refs/heads/*")
            .map_err(|e| format!("failed to push local branches: {}", e))?;
        revwalk
            .push_glob("refs/remotes/*")
            .map_err(|e| format!("failed to push remote branches: {}", e))?;
        revwalk
            .push_glob("refs/tags/*")
            .map_err(|e| format!("failed to push tags: {}", e))?;
        if refs_snapshot.is_detached && head_oid.is_some() {
            revwalk
                .push_head()
                .map_err(|e| format!("failed to push detached HEAD: {}", e))?;
        }
    } else {
        revwalk
            .push_head()
            .map_err(|e| format!("failed to push HEAD: {}", e))?;
    }

    let mut commits = Vec::with_capacity(limit);
    let mut has_more = false;
    for (idx, oid_res) in revwalk.skip(skip).enumerate() {
        let oid = oid_res.map_err(|e| format!("failed to walk commits: {}", e))?;
        if idx >= limit {
            has_more = true;
            break;
        }
        let commit = repo
            .find_commit(oid)
            .map_err(|e| format!("failed to find commit {}: {}", oid, e))?;
        commits.push(commit_to_node(&commit, &badges_by_oid));
    }

    let next_skip = if commits.is_empty() && skip == 0 {
        0
    } else {
        u32::try_from(skip.saturating_add(commits.len())).unwrap_or(u32::MAX)
    };

    Ok(GitCommitPage {
        commits,
        has_more,
        next_skip,
        head_oid,
    })
}

pub fn commit_detail(
    repo: &Repository,
    oid_hex: &str,
    parent_index: usize,
) -> Result<GitCommitDetail, String> {
    let oid = Oid::from_str(oid_hex.trim())
        .map_err(|e| format!("invalid commit OID '{}': {}", oid_hex, e))?;
    let commit = repo
        .find_commit(oid)
        .map_err(|e| format!("commit '{}' not found: {}", oid_hex, e))?;

    let parent_count = commit.parent_count();
    let parent_tree = if parent_count == 0 {
        if parent_index > 0 {
            return Err(format!(
                "parent index {} out of bounds for root commit {}",
                parent_index, oid
            ));
        }
        None
    } else {
        if parent_index >= parent_count {
            return Err(format!(
                "parent index {} out of bounds (commit {} has {} parent(s))",
                parent_index, oid, parent_count
            ));
        }
        let parent = commit
            .parent(parent_index)
            .map_err(|e| format!("failed to load parent {} of {}: {}", parent_index, oid, e))?;
        Some(
            parent
                .tree()
                .map_err(|e| format!("failed to load parent tree: {}", e))?,
        )
    };

    let commit_tree = commit
        .tree()
        .map_err(|e| format!("failed to load commit tree: {}", e))?;

    let mut diff_opts = DiffOptions::new();
    let mut diff = repo
        .diff_tree_to_tree(parent_tree.as_ref(), Some(&commit_tree), Some(&mut diff_opts))
        .map_err(|e| format!("failed to diff commit {}: {}", oid, e))?;

    let mut find_opts = DiffFindOptions::new();
    find_opts.renames(true);
    let _ = diff.find_similar(Some(&mut find_opts));

    let (files, truncated) =
        ops::collect_diff_entries(&diff, DETAIL_MAX_FILES, DETAIL_MAX_PATCH_BYTES)?;

    let refs_snapshot = list_refs(repo)?;
    let badges_by_oid = build_badges_by_oid(&refs_snapshot);
    let node = commit_to_node(&commit, &badges_by_oid);

    Ok(GitCommitDetail {
        commit: node,
        files,
        truncated,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use git2::{RepositoryInitOptions, Signature, Time};
    use std::fs;
    use std::path::{Path, PathBuf};
    use std::sync::atomic::{AtomicU64, Ordering};

    static TEST_COUNTER: AtomicU64 = AtomicU64::new(0);

    struct TempRepo {
        dir: PathBuf,
        repo: Repository,
    }

    impl TempRepo {
        fn new(prefix: &str) -> Self {
            let id = TEST_COUNTER.fetch_add(1, Ordering::Relaxed);
            let dir = std::env::temp_dir().join(format!(
                "vibearbor_history_test_{}_{}_{}",
                prefix,
                std::process::id(),
                id
            ));
            let _ = fs::remove_dir_all(&dir);
            fs::create_dir_all(&dir).expect("create temp repo dir");
            let mut opts = RepositoryInitOptions::new();
            opts.initial_head("main");
            let repo = Repository::init_opts(&dir, &opts).expect("init repo");
            Self { dir, repo }
        }

        fn commit_files(
            &self,
            files: &[(&str, Option<&str>)],
            msg: &str,
            ts: i64,
            parents: &[Oid],
        ) -> Oid {
            let mut index = self.repo.index().expect("index");
            for (rel, content) in files {
                let abs = self.dir.join(rel);
                match content {
                    Some(text) => {
                        if let Some(p) = abs.parent() {
                            fs::create_dir_all(p).expect("create parent");
                        }
                        fs::write(&abs, text).expect("write file");
                        index.add_path(Path::new(rel)).expect("add path");
                    }
                    None => {
                        if abs.exists() {
                            fs::remove_file(&abs).expect("remove file");
                        }
                        index.remove_path(Path::new(rel)).expect("remove path");
                    }
                }
            }
            index.write().expect("write index");
            let tree_id = index.write_tree().expect("write tree");
            let tree = self.repo.find_tree(tree_id).expect("find tree");

            let sig = Signature::new("Test User", "test@example.com", &Time::new(ts, 0))
                .expect("signature");
            let parent_commits: Vec<Commit<'_>> = parents
                .iter()
                .map(|id| self.repo.find_commit(*id).expect("find parent"))
                .collect();
            let parent_refs: Vec<&Commit<'_>> = parent_commits.iter().collect();

            self.repo
                .commit(Some("HEAD"), &sig, &sig, msg, &tree, &parent_refs)
                .expect("commit")
        }

        fn commit_on_branch_no_checkout(
            &self,
            update_ref: Option<&str>,
            file: &str,
            content: &str,
            msg: &str,
            ts: i64,
            parents: &[Oid],
        ) -> Oid {
            let mut tb = if let Some(first_parent) = parents.first() {
                let parent_commit = self.repo.find_commit(*first_parent).expect("parent");
                let tree = parent_commit.tree().expect("tree");
                self.repo
                    .treebuilder(Some(&tree))
                    .expect("treebuilder from parent")
            } else {
                self.repo.treebuilder(None).expect("empty treebuilder")
            };
            let blob_oid = self.repo.blob(content.as_bytes()).expect("blob");
            tb.insert(file, blob_oid, 0o100644).expect("insert blob");
            let tree_oid = tb.write().expect("write tree");
            let tree = self.repo.find_tree(tree_oid).expect("find tree");

            let sig = Signature::new("Test User", "test@example.com", &Time::new(ts, 0))
                .expect("signature");
            let parent_commits: Vec<Commit<'_>> = parents
                .iter()
                .map(|id| self.repo.find_commit(*id).expect("find parent"))
                .collect();
            let parent_refs: Vec<&Commit<'_>> = parent_commits.iter().collect();

            self.repo
                .commit(update_ref, &sig, &sig, msg, &tree, &parent_refs)
                .expect("commit")
        }
    }

    impl Drop for TempRepo {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.dir);
        }
    }

    #[test]
    fn test_empty_unborn_repo_refs_and_log() {
        let tmp = TempRepo::new("unborn");

        let refs = list_refs(&tmp.repo).expect("list_refs unborn");
        assert_eq!(refs.head_oid, None);
        assert_eq!(refs.head_branch.as_deref(), Some("main"));
        assert!(!refs.is_detached);
        assert!(refs.refs.is_empty());

        let page_head = log_graph(&tmp.repo, None, false, 1, 0, 50).expect("log_graph unborn head");
        assert!(page_head.commits.is_empty());
        assert!(!page_head.has_more);
        assert_eq!(page_head.next_skip, 0);
        assert_eq!(page_head.head_oid, None);

        let page_all = log_graph(&tmp.repo, None, true, 1, 0, 50).expect("log_graph unborn all");
        assert!(page_all.commits.is_empty());
        assert!(!page_all.has_more);
        assert_eq!(page_all.next_skip, 0);
        assert_eq!(page_all.head_oid, None);
    }

    #[test]
    fn test_list_refs_classification_sorting_and_detached_head() {
        let tmp = TempRepo::new("refs");
        let c1 = tmp.commit_files(&[("a.txt", Some("1\n"))], "c1", 1_700_000_000, &[]);
        let c2 = tmp.commit_files(&[("a.txt", Some("2\n"))], "c2", 1_700_000_100, &[c1]);

        let c1_commit = tmp.repo.find_commit(c1).unwrap();
        let c2_commit = tmp.repo.find_commit(c2).unwrap();

        // Local branches: main (current), Alpha, zeta
        tmp.repo.branch("Alpha", &c1_commit, false).unwrap();
        tmp.repo.branch("zeta", &c2_commit, false).unwrap();

        // Remote branches + symbolic origin/HEAD (must be skipped)
        tmp.repo.remote("origin", "https://example.com/repo.git").unwrap();
        tmp.repo
            .reference("refs/remotes/origin/main", c2, false, "remote main")
            .unwrap();
        tmp.repo
            .reference("refs/remotes/origin/beta", c1, false, "remote beta")
            .unwrap();
        tmp.repo
            .reference_symbolic(
                "refs/remotes/origin/HEAD",
                "refs/remotes/origin/main",
                false,
                "symbolic remote HEAD",
            )
            .unwrap();

        // Lightweight tag + annotated tag
        tmp.repo
            .tag_lightweight("v0.1.0", c1_commit.as_object(), false)
            .unwrap();
        let tagger = Signature::new("Tagger", "tag@example.com", &Time::new(1_700_000_200, 0)).unwrap();
        tmp.repo
            .tag("v1.0.0", c2_commit.as_object(), &tagger, "release 1.0.0", false)
            .unwrap();

        let snapshot = list_refs(&tmp.repo).expect("list_refs");
        assert_eq!(snapshot.head_oid.as_deref(), Some(c2.to_string().as_str()));
        assert_eq!(snapshot.head_branch.as_deref(), Some("main"));
        assert!(!snapshot.is_detached);

        // Verify symbolic origin/HEAD is excluded
        assert!(!snapshot
            .refs
            .iter()
            .any(|r| r.full_name == "refs/remotes/origin/HEAD"));

        // Verify deterministic order: current local branch first, then local alphabetical, remote alphabetical, tag alphabetical
        let ordered: Vec<(&str, GitRefKind, bool)> = snapshot
            .refs
            .iter()
            .map(|r| (r.name.as_str(), r.kind, r.is_current))
            .collect();
        assert_eq!(
            ordered,
            vec![
                ("main", GitRefKind::LocalBranch, true),
                ("Alpha", GitRefKind::LocalBranch, false),
                ("zeta", GitRefKind::LocalBranch, false),
                ("origin/beta", GitRefKind::RemoteBranch, false),
                ("origin/main", GitRefKind::RemoteBranch, false),
                ("v0.1.0", GitRefKind::Tag, false),
                ("v1.0.0", GitRefKind::Tag, false),
            ]
        );

        let origin_main = snapshot
            .refs
            .iter()
            .find(|r| r.name == "origin/main")
            .unwrap();
        assert_eq!(origin_main.remote_name.as_deref(), Some("origin"));

        // Annotated tag must peel to commit c2 OID, not tag object OID
        let v1_tag = snapshot.refs.iter().find(|r| r.name == "v1.0.0").unwrap();
        assert_eq!(v1_tag.target_oid, c2.to_string());
        assert_eq!(v1_tag.short_oid, short_oid(c2));

        // Detached HEAD
        tmp.repo.set_head_detached(c1).unwrap();
        let detached_snapshot = list_refs(&tmp.repo).expect("detached list_refs");
        assert!(detached_snapshot.is_detached);
        assert_eq!(detached_snapshot.head_branch, None);
        assert_eq!(
            detached_snapshot.head_oid.as_deref(),
            Some(c1.to_string().as_str())
        );
        assert!(detached_snapshot.refs.iter().all(|r| !r.is_current));

        let page = log_graph(&tmp.repo, None, false, 1, 0, 10).expect("detached log_graph");
        let c1_node = page.commits.iter().find(|c| c.oid == c1.to_string()).unwrap();
        assert!(c1_node
            .refs
            .iter()
            .any(|b| b.kind == GitRefKind::Head && b.name == "HEAD" && b.is_current));
    }

    #[test]
    fn test_log_graph_sort_modes_filters_pagination_and_octopus() {
        let tmp = TempRepo::new("graph");
        // Build DAG:
        // c1 (root)
        // c2 (main, parent c1)
        // c3 (feat, parent c1, newer ts than c2)
        // c4 (side, parent c1)
        // c5 (merge main + feat + side -> octopus 3 parents)
        let c1 = tmp.commit_files(
            &[("base.txt", Some("base\n"))],
            "initial subject\n\n  body line 1\nbody line 2  \n",
            1_700_000_100,
            &[],
        );
        let c2 = tmp.commit_files(&[("main.txt", Some("m\n"))], "main work", 1_700_000_200, &[c1]);
        let c3 = tmp.commit_on_branch_no_checkout(
            Some("refs/heads/feat"),
            "feat.txt",
            "f\n",
            "feat work",
            1_700_000_250,
            &[c1],
        );
        let c4 = tmp.commit_on_branch_no_checkout(
            Some("refs/heads/side"),
            "side.txt",
            "s\n",
            "side work",
            1_700_000_220,
            &[c1],
        );
        let c5 = tmp.commit_on_branch_no_checkout(
            Some("refs/heads/main"),
            "merge.txt",
            "merged\n",
            "octopus merge",
            1_700_000_300,
            &[c2, c3, c4],
        );
        // Add an unmerged branch ahead of main to test all_refs vs ref_filter
        let c6 = tmp.commit_on_branch_no_checkout(
            Some("refs/heads/extra"),
            "extra.txt",
            "e\n",
            "extra tip",
            1_700_000_400,
            &[c5],
        );

        // Sort mode 0 (TIME) & all_refs = true
        let page_time = log_graph(&tmp.repo, None, true, 0, 0, 20).expect("sort 0");
        assert_eq!(page_time.commits.len(), 6);
        assert_eq!(page_time.commits[0].oid, c6.to_string());

        // Verify subject/body splitting and octopus parentOIDs
        let c1_node = page_time
            .commits
            .iter()
            .find(|c| c.oid == c1.to_string())
            .unwrap();
        assert_eq!(c1_node.subject, "initial subject");
        assert_eq!(c1_node.body, "body line 1\nbody line 2");
        assert!(c1_node.parent_oids.is_empty());

        let c5_node = page_time
            .commits
            .iter()
            .find(|c| c.oid == c5.to_string())
            .unwrap();
        assert_eq!(
            c5_node.parent_oids,
            vec![c2.to_string(), c3.to_string(), c4.to_string()]
        );

        // Sort mode 1 (TOPOLOGICAL | TIME) on main
        let page_topo = log_graph(&tmp.repo, Some("main"), false, 1, 0, 20).expect("sort 1");
        assert_eq!(page_topo.commits.len(), 5);
        assert!(!page_topo.commits.iter().any(|c| c.oid == c6.to_string()));

        // Sort mode 2 (first-parent) on main: follows c5 -> c2 -> c1 (skips c3 and c4)
        let page_fp = log_graph(&tmp.repo, Some("main"), false, 2, 0, 20).expect("sort 2");
        let fp_oids: Vec<String> = page_fp.commits.iter().map(|c| c.oid.clone()).collect();
        assert_eq!(fp_oids, vec![c5.to_string(), c2.to_string(), c1.to_string()]);

        // ref_filter = feat (both all_refs = false and all_refs = true, verifying ref_filter precedence)
        let page_feat = log_graph(&tmp.repo, Some("feat"), false, 1, 0, 20).expect("feat");
        let feat_oids: Vec<String> = page_feat.commits.iter().map(|c| c.oid.clone()).collect();
        assert_eq!(feat_oids, vec![c3.to_string(), c1.to_string()]);

        let page_feat_all = log_graph(&tmp.repo, Some("feat"), true, 1, 0, 20).expect("feat all_refs=true");
        let feat_all_oids: Vec<String> = page_feat_all.commits.iter().map(|c| c.oid.clone()).collect();
        assert_eq!(feat_all_oids, vec![c3.to_string(), c1.to_string()]);

        // Invalid sort_mode returns Err
        let invalid_sort_err = log_graph(&tmp.repo, None, true, 99, 0, 20)
            .expect_err("invalid sort_mode must fail");
        assert!(invalid_sort_err.contains("invalid sort_mode"));

        // Invalid ref_filter returns error
        let invalid_err = log_graph(&tmp.repo, Some("refs/heads/does-not-exist"), false, 1, 0, 20)
            .expect_err("invalid ref must fail");
        assert!(invalid_err.contains("failed to resolve ref"));

        // Pagination boundaries (total 6 commits with all_refs)
        let p1 = log_graph(&tmp.repo, None, true, 1, 0, 2).expect("p1");
        assert_eq!(p1.commits.len(), 2);
        assert!(p1.has_more);
        assert_eq!(p1.next_skip, 2);

        let p2 = log_graph(&tmp.repo, None, true, 1, p1.next_skip as usize, 2).expect("p2");
        assert_eq!(p2.commits.len(), 2);
        assert!(p2.has_more);
        assert_eq!(p2.next_skip, 4);

        let p3 = log_graph(&tmp.repo, None, true, 1, p2.next_skip as usize, 2).expect("p3");
        assert_eq!(p3.commits.len(), 2);
        assert!(!p3.has_more);
        assert_eq!(p3.next_skip, 6);

        let p_past_end = log_graph(&tmp.repo, None, true, 1, 10, 2).expect("skip >= total");
        assert!(p_past_end.commits.is_empty());
        assert!(!p_past_end.has_more);
        assert_eq!(p_past_end.next_skip, 10);

        // limit > 500 clamping and limit == 0 clamping to 1
        let p_zero = log_graph(&tmp.repo, None, true, 1, 0, 0).expect("limit 0 clamped to 1");
        assert_eq!(p_zero.commits.len(), 1);
        assert!(p_zero.has_more);

        let p_huge = log_graph(&tmp.repo, None, true, 1, 0, 5000).expect("limit 5000 clamped");
        assert_eq!(p_huge.commits.len(), 6);
        assert!(!p_huge.has_more);
    }

    #[test]
    fn test_commit_detail_root_changes_rename_merge_and_truncation() {
        let tmp = TempRepo::new("detail");

        // Root commit
        let c1 = tmp.commit_files(
            &[
                ("old.txt", Some("alpha\nbeta\n")),
                ("keep.txt", Some("k1\n")),
                ("delete_me.txt", Some("gone\n")),
            ],
            "root commit",
            1_700_000_000,
            &[],
        );
        let root_detail = commit_detail(&tmp.repo, &c1.to_string(), 0).expect("root detail");
        assert!(!root_detail.truncated);
        assert_eq!(root_detail.files.len(), 3);
        assert!(commit_detail(&tmp.repo, &c1.to_string(), 1).is_err());

        // Normal commit with add, modify, delete, and rename
        let c2 = tmp.commit_files(
            &[
                ("old.txt", None),
                ("delete_me.txt", None),
                ("renamed.txt", Some("alpha\nbeta\n")),
                ("keep.txt", Some("k1\nk2\n")),
                ("added.txt", Some("new file\n")),
            ],
            "changes commit",
            1_700_000_100,
            &[c1],
        );
        let c2_detail = commit_detail(&tmp.repo, &c2.to_string(), 0).expect("c2 detail");
        assert!(!c2_detail.truncated);
        assert!(c2_detail
            .files
            .iter()
            .any(|f| f.path == "added.txt" && f.old_path.is_none() && f.additions == 1));
        assert!(c2_detail
            .files
            .iter()
            .any(|f| f.path == "keep.txt" && f.additions == 1 && f.deletions == 0));
        assert!(c2_detail
            .files
            .iter()
            .any(|f| f.path == "delete_me.txt" && f.additions == 0 && f.deletions == 1));
        assert!(c2_detail
            .files
            .iter()
            .any(|f| f.path == "renamed.txt" && f.old_path.as_deref() == Some("old.txt")));

        // Merge commit: test parent_index = 0 vs 1 and out-of-bounds parent_index = 2
        let side = tmp.commit_on_branch_no_checkout(
            Some("refs/heads/side"),
            "side.txt",
            "from side\n",
            "side commit",
            1_700_000_150,
            &[c1],
        );
        let merge_oid = tmp.commit_on_branch_no_checkout(
            Some("refs/heads/main"),
            "side.txt",
            "from side\n",
            "merge side",
            1_700_000_200,
            &[c2, side],
        );

        let merge_p0 = commit_detail(&tmp.repo, &merge_oid.to_string(), 0).expect("merge p0");
        assert!(merge_p0.files.iter().any(|f| f.path == "side.txt"));

        let merge_p1 = commit_detail(&tmp.repo, &merge_oid.to_string(), 1).expect("merge p1");
        assert!(merge_p1.files.iter().any(|f| f.path == "added.txt"));
        assert!(commit_detail(&tmp.repo, &merge_oid.to_string(), 2).is_err());

        // Patch byte truncation (> 256 KiB)
        let big_content = "0123456789abcdef\n".repeat(20_000); // ~340 KB
        let big_commit = tmp.commit_on_branch_no_checkout(
            Some("refs/heads/main"),
            "big.txt",
            &big_content,
            "big file",
            1_700_000_300,
            &[merge_oid],
        );
        let big_detail = commit_detail(&tmp.repo, &big_commit.to_string(), 0).expect("big detail");
        assert!(big_detail.truncated);
        assert_eq!(big_detail.files.len(), 1);
        assert!(big_detail.files[0].patch.len() <= DETAIL_MAX_PATCH_BYTES);

        // Sync index/workdir to main before adding 205 files
        tmp.repo
            .checkout_head(Some(git2::build::CheckoutBuilder::new().force()))
            .unwrap();

        // File count truncation (> 200 files)
        let many_files: Vec<(String, String)> = (0..205)
            .map(|i| (format!("many/file_{:03}.txt", i), format!("line {}\n", i)))
            .collect();
        let many_refs: Vec<(&str, Option<&str>)> = many_files
            .iter()
            .map(|(p, c)| (p.as_str(), Some(c.as_str())))
            .collect();
        let many_commit = tmp.commit_files(&many_refs, "many files", 1_700_000_400, &[big_commit]);
        let many_detail =
            commit_detail(&tmp.repo, &many_commit.to_string(), 0).expect("many detail");
        assert!(many_detail.truncated);
        assert_eq!(many_detail.files.len(), DETAIL_MAX_FILES);

        // Invalid / unknown OIDs
        assert!(commit_detail(&tmp.repo, "not-a-hex-oid", 0).is_err());
        assert!(commit_detail(&tmp.repo, "0000000000000000000000000000000000000000", 0).is_err());
    }

    #[test]
    fn test_commit_detail_binary_and_multifile_utf8_byte_budget_truncation() {
        let tmp = TempRepo::new("binary_utf8");

        // Binary file commit
        let mut tb = tmp.repo.treebuilder(None).unwrap();
        let bin_blob = tmp.repo.blob(b"\x00\x01\x02\xff\xfe\x00binary-payload").unwrap();
        tb.insert("image.bin", bin_blob, 0o100644).unwrap();
        let tree_oid = tb.write().unwrap();
        let tree = tmp.repo.find_tree(tree_oid).unwrap();
        let sig = Signature::new("Test User", "test@example.com", &Time::new(1_700_000_000, 0)).unwrap();
        let bin_oid = tmp
            .repo
            .commit(Some("HEAD"), &sig, &sig, "binary commit", &tree, &[])
            .unwrap();

        let bin_detail = commit_detail(&tmp.repo, &bin_oid.to_string(), 0).expect("binary detail");
        assert!(!bin_detail.truncated);
        assert_eq!(bin_detail.files.len(), 1);
        assert_eq!(bin_detail.files[0].path, "image.bin");
        assert_eq!(bin_detail.files[0].additions, 0);
        assert_eq!(bin_detail.files[0].deletions, 0);

        // Multi-file UTF-8 multi-byte boundary truncation in collect_diff_entries:
        // File 1 ("a_utf8.txt") exceeds budget mid-UTF-8; File 2 ("b_tiny.txt") must have an empty patch.
        tmp.repo
            .checkout_head(Some(git2::build::CheckoutBuilder::new().force()))
            .unwrap();
        let utf8_body = "é😀漢字".repeat(30); // multi-byte UTF-8 sequence
        let c2 = tmp.commit_files(
            &[
                ("a_utf8.txt", Some(&utf8_body)),
                ("b_tiny.txt", Some("tiny\n")),
            ],
            "utf8 + tiny",
            1_700_000_100,
            &[bin_oid],
        );
        let parent_tree = tmp.repo.find_commit(bin_oid).unwrap().tree().unwrap();
        let c2_tree = tmp.repo.find_commit(c2).unwrap().tree().unwrap();
        let mut diff_opts = DiffOptions::new();
        let diff = tmp
            .repo
            .diff_tree_to_tree(Some(&parent_tree), Some(&c2_tree), Some(&mut diff_opts))
            .unwrap();

        let budget = 140usize;
        let (entries, truncated) = ops::collect_diff_entries(&diff, 200, budget).expect("collect");
        assert!(truncated);
        assert_eq!(entries.len(), 2);
        let a_entry = entries.iter().find(|e| e.path == "a_utf8.txt").unwrap();
        let b_entry = entries.iter().find(|e| e.path == "b_tiny.txt").unwrap();
        assert!(!a_entry.patch.is_empty());
        assert!(a_entry.patch.len() <= budget);
        assert!(b_entry.patch.is_empty(), "subsequent file must have empty patch once budget is exhausted, got: {:?}", b_entry.patch);
    }
}
