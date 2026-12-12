//! Per-repository settings live in the repository's own git config (`strand.*`), so they travel
//! with the clone's .git and need no app database.

use std::time::{Duration, SystemTime};

use crate::{
    CoreError, RepoHandle,
    ops::{git, git_write},
};

/// Commit-graph files older than this are rewritten by maintain().
const GRAPH_MAX_AGE: Duration = Duration::from_secs(24 * 60 * 60);

#[uniffi::export]
impl RepoHandle {
    /// False once `git config strand.ai false` is set for this repository.
    pub fn ai_enabled(&self) -> Result<bool, CoreError> {
        Ok(git(&self.workdir_path()?, &["config", "--bool", "strand.ai"], &[1])?.trim() != "false")
    }

    pub fn set_ai_enabled(&self, enabled: bool) -> Result<(), CoreError> {
        let _guard = self.write_lock.lock().unwrap_or_else(|e| e.into_inner());
        git_write(&self.workdir_path()?, &["config", "--local", "--bool", "strand.ai", if enabled { "true" } else { "false" }], None).map(drop)
    }

    /// Background upkeep for large histories: writes the commit-graph (with changed-path filters)
    /// when it is missing or older than a day, which speeds up history and path-limited logs.
    /// Returns whether it ran. Safe while others work: git writes it atomically.
    pub fn maintain(&self) -> Result<bool, CoreError> {
        let r = self.repo.to_thread_local();
        let info = r.objects.store_ref().path().join("info");
        let fresh = |p: std::path::PathBuf| {
            p.metadata().and_then(|m| m.modified()).ok().and_then(|t| SystemTime::now().duration_since(t).ok()).is_some_and(|age| age < GRAPH_MAX_AGE)
        };
        if fresh(info.join("commit-graph")) || fresh(info.join("commit-graphs").join("commit-graph-chain")) {
            return Ok(false);
        }
        git_write(&self.workdir_path()?, &["commit-graph", "write", "--reachable", "--changed-paths", "--no-progress"], None)?;
        Ok(true)
    }
}
