//! Write operations. All of them run through `mutate`: one at a time per repository,
//! each recorded in the oplog together with the git commands that undo it.

use std::path::{Path, PathBuf};

use crate::{
    CoreError, RepoHandle,
    oplog::{self, Head},
    ops::{git, git_write},
};

/// Builds an owned argv for an undo entry.
pub(crate) fn argv(args: &[&str]) -> Vec<String> {
    args.iter().map(|s| s.to_string()).collect()
}

fn current_head(dir: &Path) -> Result<Head, CoreError> {
    let branch = git(dir, &["symbolic-ref", "-q", "HEAD"], &[1])?.trim().to_string();
    let commit = git(dir, &["rev-parse", "-q", "--verify", "HEAD"], &[1])?.trim().to_string();
    Ok(Head { branch, commit })
}

/// True for undo commands that are only right from where the operation left HEAD: run anywhere else
/// they would move another branch, drop commits made since, or bring back an outdated index.
/// Getting files back from a checkpoint, a stash or a config change is fine anywhere.
fn needs_head(cmd: &[String]) -> bool {
    if matches!(cmd, [verb, name, ..] if verb == "update-ref" && name.starts_with("refs/otto/")) {
        return false; // a deleted checkpoint
    }
    matches!(
        cmd.iter().map(String::as_str).collect::<Vec<_>>()[..],
        ["reset" | "read-tree" | "update-ref" | "update-index" | "switch", ..] | ["branch", "-D", ..] | ["checkout", "-m", ..]
    )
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
        self.log_op(op, undo)
    }

    /// Adds a finished operation to the undo history.
    pub(crate) fn log_op(&self, op: &str, undo: Vec<Vec<String>>) -> Result<(), CoreError> {
        let head = current_head(&self.workdir_path()?).ok();
        oplog::record(&self.git_dir_path(), op, undo, head)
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
            .ok_or_else(|| CoreError::coded("nothing_to_undo", &[], "Nothing to undo"))?;
        let dir = self.workdir_path()?;
        if let Some(left) = entry.head.as_ref().filter(|_| entry.undo.iter().any(|c| needs_head(c))) {
            let now = current_head(&dir)?;
            if now.branch != left.branch {
                let name = left.branch.strip_prefix("refs/heads/").unwrap_or("the commit it was made on");
                if !left.branch.is_empty() && git(&dir, &["show-ref", "--verify", "-q", &left.branch], &[]).is_err() {
                    return Err(CoreError::Git {
                        msg: format!("{} was done on {name}, which was renamed or deleted since. Undoing it needs that branch back.", entry.op),
                    });
                }
                return Err(CoreError::Git { msg: format!("{} was done on {name}. Switch back to it to undo it.", entry.op) });
            }
            if now.commit != left.commit {
                oplog::pop(&git_dir)?;
                return Err(CoreError::Git {
                    msg: format!("{} can't be undone any more: the branch has moved since, outside Otto. It was removed from the undo history.", entry.op),
                });
            }
        }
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
