//! Network: fetch, pull, push through the git CLI, so credential helpers, SSH agents and
//! the user's pull.rebase / pull.ff settings apply. Prompts can't be shown, so they fail fast.

use std::path::Path;

use crate::{
    CoreError, RepoHandle,
    ops::{git, git_write},
    outgoing::default_remote,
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

    /// `git pull` with the user's configured strategy, or a merge without one: git itself only explains
    /// its settings then when both sides have new commits. Undoable when it moved HEAD;
    /// an up-to-date pull leaves no entry. A pull that stops on conflicts returns git's message.
    pub fn pull(&self) -> Result<(), CoreError> {
        let _guard = self.write_lock.lock().unwrap_or_else(|e| e.into_inner());
        let dir = self.workdir_path()?;
        let before = head(&dir)?;
        let chosen = ["pull.rebase", "pull.ff"].iter().any(|k| git(&dir, &["config", "--get", k], &[]).is_ok());
        // Not --no-rebase, which would win over the branch's own setting (branch.<name>.rebase).
        let args: &[&str] = if chosen { &["pull"] } else { &["-c", "pull.rebase=false", "pull"] };
        git_write(&dir, args, None)?;
        if head(&dir)? != before && !before.is_empty() {
            self.log_op("Pull", vec![argv(&["reset", "--keep", &before])])?;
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
            let remote = default_remote(dir)?;
            if !has_upstream {
                args.extend(["-u", &remote, "HEAD"]);
            }
            git_write(dir, &args, None)?;
            Ok(vec![])
        })
    }
}
