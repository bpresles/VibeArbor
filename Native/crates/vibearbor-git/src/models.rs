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
