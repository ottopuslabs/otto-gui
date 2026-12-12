//! Network: fetch, pull, push through the git CLI, so credential helpers, SSH agents and
//! the user's pull.rebase / pull.ff settings apply. Prompts can't be shown, so they fail fast.

use std::path::Path;

use crate::{
    CoreError, RepoHandle, oplog,
    ops::{git, git_write},
    write::argv,
};

fn head(dir: &Path) -> Result<String, CoreError> {
    Ok(git(dir, &["rev-parse", "-q", "--verify", "HEAD"], &[1])?.trim().to_string())
}

#[uniffi::export]
impl RepoHandle {
    /// Fetches all remotes and prunes deleted branches. Touches only remote refs: not in the undo log.
    pub fn fetch(&self) -> Result<(), CoreError> {
        let _guard = self.write_lock.lock().unwrap_or_else(|e| e.into_inner());
        git_write(&self.workdir_path()?, &["fetch", "--all", "--prune"], None).map(drop)
    }

    /// `git pull` with the user's configured strategy. Undoable when it moved HEAD;
    /// an up-to-date pull leaves no entry. A pull that stops on conflicts returns git's message.
    pub fn pull(&self) -> Result<(), CoreError> {
        let _guard = self.write_lock.lock().unwrap_or_else(|e| e.into_inner());
        let dir = self.workdir_path()?;
        let before = head(&dir)?;
        git_write(&dir, &["pull"], None)?;
        if head(&dir)? != before && !before.is_empty() {
            oplog::record(&self.git_dir_path(), "Pull", vec![argv(&["reset", "--keep", &before])])?;
        }
        Ok(())
    }

    /// Pushes the current branch, setting its upstream on first push ("origin", or the only remote).
    /// `force` uses --force-with-lease. Recorded as not undoable, so undo can't silently
    /// rewrite commits that are already on the remote.
    pub fn push(&self, force: bool) -> Result<(), CoreError> {
        self.mutate("Push", |dir| {
            let mut args = vec!["push"];
            if force {
                args.push("--force-with-lease");
            }
            let has_upstream = git(dir, &["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"], &[]).is_ok();
            let remotes = git(dir, &["remote"], &[])?;
            let remote = match remotes.lines().collect::<Vec<_>>()[..] {
                [] => return Err(CoreError::Git { msg: "This repository has no remote to push to".into() }),
                [only] => only.to_string(),
                _ => "origin".to_string(),
            };
            if !has_upstream {
                args.extend(["-u", &remote, "HEAD"]);
            }
            git_write(dir, &args, None)?;
            Ok(vec![])
        })
    }
}
