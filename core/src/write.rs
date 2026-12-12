//! Write operations. All of them run through `mutate`: one at a time per repository,
//! each recorded in the oplog together with the git commands that undo it.

use std::path::{Path, PathBuf};

use crate::{CoreError, RepoHandle, oplog, ops::git_write};

/// Builds an owned argv for an undo entry.
pub(crate) fn argv(args: &[&str]) -> Vec<String> {
    args.iter().map(|s| s.to_string()).collect()
}

impl RepoHandle {
    pub(crate) fn workdir_path(&self) -> Result<PathBuf, CoreError> {
        self.repo.to_thread_local().workdir().map(Path::to_path_buf).ok_or_else(|| CoreError::Git { msg: "bare repository".into() })
    }

    pub(crate) fn git_dir_path(&self) -> PathBuf {
        self.repo.to_thread_local().git_dir().to_path_buf()
    }

    /// Runs `f` (which performs the change and returns its undo commands) under the write lock,
    /// then records it. An empty undo list marks the operation as not undoable (e.g. push).
    pub(crate) fn mutate(&self, op: &str, f: impl FnOnce(&Path) -> Result<Vec<Vec<String>>, CoreError>) -> Result<(), CoreError> {
        let _guard = self.write_lock.lock().unwrap_or_else(|e| e.into_inner());
        let undo = f(&self.workdir_path()?)?;
        oplog::record(&self.git_dir_path(), op, undo)
    }
}

#[uniffi::export]
impl RepoHandle {
    /// Name of the operation `undo()` would revert, or None if the last one can't be undone.
    pub fn undo_label(&self) -> Option<String> {
        oplog::last(&self.git_dir_path()).filter(|e| !e.undo.is_empty()).map(|e| e.op)
    }

    /// Reverts the most recent operation. Returns its name.
    pub fn undo(&self) -> Result<String, CoreError> {
        let _guard = self.write_lock.lock().unwrap_or_else(|e| e.into_inner());
        let git_dir = self.git_dir_path();
        let entry = oplog::last(&git_dir)
            .filter(|e| !e.undo.is_empty())
            .ok_or_else(|| CoreError::Git { msg: "Nothing to undo".into() })?;
        let dir = self.workdir_path()?;
        for cmd in &entry.undo {
            let args: Vec<&str> = cmd.iter().map(String::as_str).collect();
            if let Err(e) = git_write(&dir, &args, None) {
                // An undo that can't apply any more (e.g. resolving a conflict after the merge was
                // committed) would block the history forever: drop it and say so.
                oplog::pop(&git_dir)?;
                return Err(CoreError::Git { msg: format!("Couldn't undo {}; it was removed from the undo history.\n\n{e}", entry.op) });
            }
        }
        oplog::pop(&git_dir)?;
        Ok(entry.op)
    }
}
