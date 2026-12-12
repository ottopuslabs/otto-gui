//! Staging: whole files, hunks and single lines. Hunks and lines go through `git apply`
//! with patches built from the diff the user is looking at, so a stale view fails cleanly.

use std::path::Path;

use crate::{
    ChangeKind, ChangeRow, CoreError, RepoHandle,
    checkpoint::snapshot,
    diff::{Hunk, patch},
    ops::{git, git_write},
    write::argv,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum HunkAction {
    /// Worktree → index (row must be unstaged).
    Stage,
    /// Index → back to HEAD (row must be staged).
    Unstage,
    /// Drop from the working tree (row must be unstaged). Undoable via an automatic checkpoint.
    Discard,
}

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

    /// Applies one hunk of `row`'s diff, or only the hunk lines at indices `lines`.
    /// `hunk` is what the user saw; if the file changed since, git refuses and nothing happens.
    pub fn apply_hunk(&self, row: ChangeRow, hunk: Hunk, lines: Option<Vec<u32>>, action: HunkAction) -> Result<(), CoreError> {
        if row.kind != ChangeKind::Modified {
            return Err(CoreError::Git { msg: "Hunks can only be staged in modified files; stage the whole file instead".into() });
        }
        if row.staged != (action == HunkAction::Unstage) {
            return Err(CoreError::Git { msg: format!("{action:?} doesn't apply to this side of the diff") });
        }
        let reverse = action != HunkAction::Stage;
        let p = patch(&row.path, &hunk, lines.as_deref(), reverse);
        let git_dir = self.git_dir_path();
        let name = match (action, lines.is_some()) {
            (HunkAction::Stage, false) => "Stage Hunk",
            (HunkAction::Stage, true) => "Stage Lines",
            (HunkAction::Unstage, false) => "Unstage Hunk",
            (HunkAction::Unstage, true) => "Unstage Lines",
            (HunkAction::Discard, false) => "Discard Hunk",
            (HunkAction::Discard, true) => "Discard Lines",
        };
        self.mutate(name, |dir| {
            let mut args = vec!["apply", "--recount", "--whitespace=nowarn"];
            let undo = if action == HunkAction::Discard {
                let cp = snapshot(dir, &git_dir, "Before discarding a hunk")?;
                vec![argv(&["restore", &format!("--source={cp}"), "--worktree", "--", &row.path])]
            } else {
                args.push("--cached");
                index_undo(dir)
            };
            if reverse {
                args.push("-R");
            }
            args.push("-");
            git_write(dir, &args, Some(&p))?;
            Ok(undo)
        })
    }
}
