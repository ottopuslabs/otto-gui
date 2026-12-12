//! Read side: gix only. Writes will go through the `git` CLI (ops.rs, M2).

use std::sync::Arc;

use gix::status::{UntrackedFiles, index_worktree::iter::Summary};

use crate::CoreError;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ChangeKind {
    Added,
    Modified,
    Deleted,
    Renamed,
    TypeChange,
    Untracked,
    Conflicted,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ChangeRow {
    pub path: String,
    pub kind: ChangeKind,
    /// true = HEAD↔index (staged), false = index↔worktree.
    pub staged: bool,
}

#[derive(uniffi::Object)]
pub struct RepoHandle {
    repo: gix::ThreadSafeRepository,
}

#[uniffi::export]
impl RepoHandle {
    #[uniffi::constructor]
    pub fn open(path: String) -> Result<Arc<Self>, CoreError> {
        let repo = gix::ThreadSafeRepository::discover(&path).map_err(CoreError::git)?;
        Ok(Arc::new(Self { repo }))
    }

    pub fn workdir(&self) -> String {
        let r = self.repo.to_thread_local();
        r.workdir().unwrap_or(r.git_dir()).display().to_string()
    }

    /// Short branch name, or abbreviated commit id when detached.
    pub fn head_name(&self) -> Result<String, CoreError> {
        let r = self.repo.to_thread_local();
        if let Some(name) = r.head_name().map_err(CoreError::git)? {
            return Ok(name.shorten().to_string());
        }
        Ok(r.head_id().map_err(CoreError::git)?.shorten_or_id().to_string())
    }

    /// Staged rows first, then worktree rows; each group sorted by path.
    pub fn status(&self) -> Result<Vec<ChangeRow>, CoreError> {
        let r = self.repo.to_thread_local();
        let iter = r
            .status(gix::progress::Discard)
            .map_err(CoreError::git)?
            .untracked_files(UntrackedFiles::Files)
            .into_iter(None)
            .map_err(CoreError::git)?;

        let mut rows = Vec::new();
        for item in iter {
            let row = match item.map_err(CoreError::git)? {
                gix::status::Item::IndexWorktree(i) => {
                    let Some(s) = i.summary() else { continue };
                    let kind = match s {
                        Summary::Added => ChangeKind::Untracked,
                        Summary::Removed => ChangeKind::Deleted,
                        Summary::Modified => ChangeKind::Modified,
                        Summary::TypeChange => ChangeKind::TypeChange,
                        Summary::Renamed | Summary::Copied => ChangeKind::Renamed,
                        Summary::IntentToAdd => ChangeKind::Added,
                        Summary::Conflict => ChangeKind::Conflicted,
                    };
                    ChangeRow { path: i.rela_path().to_string(), kind, staged: false }
                }
                gix::status::Item::TreeIndex(c) => {
                    use gix::diff::index::ChangeRef::*;
                    let kind = match &c {
                        Addition { .. } => ChangeKind::Added,
                        Deletion { .. } => ChangeKind::Deleted,
                        Modification { .. } => ChangeKind::Modified,
                        Rewrite { .. } => ChangeKind::Renamed,
                    };
                    ChangeRow { path: c.location().to_string(), kind, staged: true }
                }
            };
            rows.push(row);
        }
        rows.sort_by(|a, b| b.staged.cmp(&a.staged).then_with(|| a.path.cmp(&b.path)));
        Ok(rows)
    }
}
