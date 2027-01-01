use serde::Serialize;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum GitFileChangeStatus {
    Added,
    Modified,
    Deleted,
    Renamed,
    Untracked,
    Conflicted,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct GitFileChange {
    pub path: String,
    pub status: GitFileChangeStatus,
    pub staged: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GitRepoStatus {
    pub branch: String,
    #[serde(rename = "headOID")]
    pub head_oid: Option<String>,
    pub is_detached: bool,
    pub changes: Vec<GitFileChange>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GitDiffEntry {
    pub path: String,
    pub old_path: Option<String>,
    pub patch: String,
    pub additions: usize,
    pub deletions: usize,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GitWorktreeInfo {
    pub name: String,
    pub path: String,
    pub branch: Option<String>,
    #[serde(rename = "headOID")]
    pub head_oid: Option<String>,
    pub is_main: bool,
    pub is_locked: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum GitRefKind {
    Head,
    LocalBranch,
    RemoteBranch,
    Tag,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GitRefBadge {
    pub name: String,
    pub full_name: String,
    pub kind: GitRefKind,
    pub is_current: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GitRefItem {
    pub name: String,
    pub full_name: String,
    pub kind: GitRefKind,
    #[serde(rename = "targetOID")]
    pub target_oid: String,
    #[serde(rename = "shortOID")]
    pub short_oid: String,
    pub is_current: bool,
    pub remote_name: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GitRefsSnapshot {
    #[serde(rename = "headOID")]
    pub head_oid: Option<String>,
    pub head_branch: Option<String>,
    pub is_detached: bool,
    pub refs: Vec<GitRefItem>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GitCommitNode {
    #[serde(rename = "oid")]
    pub oid: String,
    #[serde(rename = "shortOID")]
    pub short_oid: String,
    #[serde(rename = "parentOIDs")]
    pub parent_oids: Vec<String>,
    pub subject: String,
    pub body: String,
    pub author_name: String,
    pub author_email: String,
    pub author_timestamp: i64,
    pub committer_timestamp: i64,
    pub refs: Vec<GitRefBadge>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GitCommitPage {
    pub commits: Vec<GitCommitNode>,
    pub has_more: bool,
    pub next_skip: u32,
    #[serde(rename = "headOID")]
    pub head_oid: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GitCommitDetail {
    pub commit: GitCommitNode,
    pub files: Vec<GitDiffEntry>,
    pub truncated: bool,
}
