//! Staging: whole files (stage, unstage, discard).

use std::path::Path;

use crate::{
    ChangeKind, ChangeRow, CoreError, RepoHandle,
    checkpoint::snapshot,
    ops::{git, git_write},
    write::argv,
};

/// Undo for index-only changes: put back the whole index as it was.
/// None while the index has conflicts (write-tree refuses); such operations are not undoable.
// ponytail: restores the entire index, so an undo also reverts staging another process did in between.
fn index_undo(dir: &Path) -> Vec<Vec<String>> {
    match git(dir, &["write-tree"], &[]) {
        Ok(tree) => vec![argv(&["read-tree", tree.trim()])],
        Err(_) => vec![],
    }
}

fn has_head(dir: &Path) -> bool {
    git(dir, &["rev-parse", "-q", "--verify", "HEAD"], &[]).is_ok()
}

#[uniffi::export]
impl RepoHandle {
    pub fn stage(&self, paths: Vec<String>) -> Result<(), CoreError> {
        self.mutate("Stage", |dir| {
            let undo = index_undo(dir);
            let mut args = vec!["add", "-A", "--"];
            args.extend(paths.iter().map(String::as_str));
            git_write(dir, &args, None)?;
            Ok(undo)
        })
    }

    pub fn unstage(&self, paths: Vec<String>) -> Result<(), CoreError> {
        self.mutate("Unstage", |dir| {
            let undo = index_undo(dir);
            let mut args = if has_head(dir) { vec!["restore", "--staged", "--"] } else { vec!["rm", "--cached", "-q", "-r", "--"] };
            args.extend(paths.iter().map(String::as_str));
            git_write(dir, &args, None)?;
            Ok(undo)
        })
    }

    /// Drops unstaged changes of `rows` (untracked files are deleted). Staged changes are kept.
    pub fn discard(&self, rows: Vec<ChangeRow>) -> Result<(), CoreError> {
        if rows.iter().any(|r| r.staged) {
            return Err(CoreError::Git { msg: "Only unstaged changes can be discarded".into() });
        }
        let git_dir = self.git_dir_path();
        self.mutate("Discard Changes", |dir| {
            let cp = snapshot(dir, &git_dir, "Before discarding changes")?;
            let (untracked, tracked): (Vec<&ChangeRow>, Vec<&ChangeRow>) = rows.iter().partition(|r| r.kind == ChangeKind::Untracked);
            for (base, group) in [(&["restore", "--worktree", "--"][..], tracked), (&["clean", "-f", "-q", "--"][..], untracked)] {
                if !group.is_empty() {
                    let mut args = base.to_vec();
                    args.extend(group.iter().map(|r| r.path.as_str()));
                    git_write(dir, &args, None)?;
                }
            }
            let mut undo = argv(&["restore", &format!("--source={cp}"), "--worktree", "--"]);
            undo.extend(rows.iter().map(|r| r.path.clone()));
            Ok(vec![undo])
        })
    }
}
