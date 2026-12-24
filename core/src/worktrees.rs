//! Worktrees: one checkout per agent task, so parallel agents never touch the same files.

use std::path::{Path, PathBuf};

use crate::{
    CoreError, RepoHandle,
    ops::{git, git_write},
    write::argv,
};

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WorktreeRow {
    pub path: String,
    /// Short branch name; None when detached.
    pub branch: Option<String>,
    pub head: String,
    /// The repository's main working tree.
    pub is_main: bool,
    /// The worktree this handle was opened on.
    pub is_current: bool,
    pub locked: bool,
    /// Its directory is gone; `git worktree prune` would remove the entry.
    pub prunable: bool,
}

fn parse(porcelain: &str, current: &Path) -> Vec<WorktreeRow> {
    let canon = |p: &Path| p.canonicalize().unwrap_or_else(|_| p.to_path_buf());
    let current = canon(current);
    porcelain
        .split("\n\n")
        .filter(|b| !b.trim().is_empty())
        .enumerate()
        .filter_map(|(i, block)| {
            let mut row = WorktreeRow { path: String::new(), branch: None, head: String::new(), is_main: i == 0, is_current: false, locked: false, prunable: false };
            for line in block.lines() {
                let (key, value) = line.split_once(' ').unwrap_or((line, ""));
                match key {
                    "worktree" => row.path = value.to_string(),
                    "HEAD" => row.head = value.to_string(),
                    "branch" => row.branch = Some(value.trim_start_matches("refs/heads/").to_string()),
                    "locked" => row.locked = true,
                    "prunable" => row.prunable = true,
                    _ => {}
                }
            }
            if row.path.is_empty() {
                return None;
            }
            row.is_current = canon(Path::new(&row.path)) == current;
            Some(row)
        })
        .collect()
}

#[uniffi::export]
impl RepoHandle {
    /// Main worktree first, then linked ones in git's order.
    pub fn worktrees(&self) -> Result<Vec<WorktreeRow>, CoreError> {
        let dir = self.workdir_path()?;
        Ok(parse(&git(&dir, &["worktree", "list", "--porcelain"], &[])?, &dir))
    }

    /// Where a new worktree for `name` goes by default: next to the main worktree,
    /// in `<repo>.worktrees/<name>` (slashes in branch names become dashes).
    pub fn default_worktree_path(&self, name: String) -> Result<String, CoreError> {
        let main = self.worktrees()?.into_iter().next().map(|w| PathBuf::from(w.path)).unwrap_or(self.workdir_path()?);
        let repo = main.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| "repo".into());
        let parent = main.parent().map(Path::to_path_buf).unwrap_or_else(|| main.clone());
        Ok(parent.join(format!("{repo}.worktrees")).join(name.replace('/', "-")).display().to_string())
    }

    /// Adds a worktree at `path` on `branch`: a new branch from `start` (default HEAD) when
    /// `create`, otherwise an existing one. Undo removes it again, refusing if it has changes.
    pub fn add_worktree(&self, path: String, branch: String, create: bool, start: Option<String>) -> Result<(), CoreError> {
        self.mutate(&format!("Add Worktree {branch}"), |dir| {
            let mut args = vec!["worktree", "add"];
            if create {
                args.extend(["-b", &branch, &path]);
                if let Some(s) = &start {
                    args.push(s);
                }
            } else {
                args.extend([path.as_str(), branch.as_str()]);
            }
            // git creates the branch before it checks the folder, so a refused add would leave
            // it behind and make the retry fail with "branch already exists".
            let is_new = create && git(dir, &["rev-parse", "-q", "--verify", &format!("refs/heads/{branch}")], &[1])?.trim().is_empty();
            if let Err(e) = git_write(dir, &args, None) {
                if is_new {
                    let _ = git_write(dir, &["branch", "-D", &branch], None);
                }
                return Err(e);
            }
            let mut undo = vec![argv(&["worktree", "remove", &path])];
            if create {
                undo.push(argv(&["branch", "-D", &branch]));
            }
            Ok(undo)
        })
    }

    /// Removes the worktree at `path` (its branch stays). Without `force`, git refuses when it has
    /// uncommitted changes. Undo checks the same branch (or commit) out there again.
    pub fn remove_worktree(&self, path: String, force: bool) -> Result<(), CoreError> {
        let row = self
            .worktrees()?
            .into_iter()
            .find(|w| w.path == path)
            .ok_or_else(|| CoreError::Git { msg: format!("{path} is not a worktree of this repository") })?;
        if row.is_main || row.is_current {
            return Err(CoreError::coded("worktree_protected", &[], "The main worktree and the one open in this window can't be removed"));
        }
        self.mutate(&format!("Remove Worktree {}", row.branch.as_deref().unwrap_or(&path)), |dir| {
            let mut args = vec!["worktree", "remove"];
            if force {
                args.push("--force");
            }
            args.push(&path);
            git_write(dir, &args, None)?;
            Ok(vec![match &row.branch {
                Some(b) => argv(&["worktree", "add", &path, b]),
                None => argv(&["worktree", "add", "--detach", &path, &row.head]),
            }])
        })
    }
}

impl RepoHandle {
    /// The error for a branch that can't be checked out here because another worktree has it.
    pub(crate) fn in_worktree(&self, branch: &str) -> Option<CoreError> {
        let holder = self.worktrees().ok()?.into_iter().find(|w| !w.is_current && w.branch.as_deref() == Some(branch))?;
        let msg = format!("{branch} is checked out in another worktree: {}", holder.path);
        Some(CoreError::coded("branch_in_worktree", &[branch, &holder.path], msg))
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn parses_porcelain() {
        let out = "worktree /r\nHEAD aaa\nbranch refs/heads/main\n\nworktree /r.wt/x\nHEAD bbb\ndetached\nlocked reason\n\nworktree /gone\nHEAD ccc\nbranch refs/heads/feature/y\nprunable gitdir file points to non-existent location\n";
        let rows = super::parse(out, std::path::Path::new("/r.wt/x"));
        assert_eq!(rows.len(), 3);
        assert!(rows[0].is_main && rows[0].branch.as_deref() == Some("main"));
        assert!(rows[1].is_current && rows[1].branch.is_none() && rows[1].locked && rows[1].head == "bbb");
        assert!(rows[2].prunable && rows[2].branch.as_deref() == Some("feature/y"));
    }
}
