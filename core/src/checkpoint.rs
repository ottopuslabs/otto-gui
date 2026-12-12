//! Checkpoints: full working-tree snapshots (tracked + untracked, minus ignored) stored as commits
//! under refs/strand/checkpoints/*. Taken without touching the real index or the working tree,
//! so they are safe while an agent is working. Discard takes one automatically.

use std::{
    ffi::OsStr,
    fs,
    path::Path,
    time::{SystemTime, UNIX_EPOCH},
};

use crate::{
    CoreError, RepoHandle,
    ops::{git, git_write, git_write_env},
    write::argv,
};

const PREFIX: &str = "refs/strand/checkpoints/";
const KEEP: usize = 50;

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct Checkpoint {
    pub id: String,
    pub label: String,
    /// Seconds since the Unix epoch.
    pub time: i64,
}

/// Snapshots the working tree into a checkpoint commit and returns its id.
pub(crate) fn snapshot(workdir: &Path, git_dir: &Path, label: &str) -> Result<String, CoreError> {
    let tmp = git_dir.join("strand").join("checkpoint.index");
    fs::create_dir_all(tmp.parent().unwrap()).map_err(|e| CoreError::Git { msg: format!("checkpoint: {e}") })?;
    let _ = fs::remove_file(&tmp);
    // Start from the real index so unchanged files are not re-hashed.
    let _ = fs::copy(git_dir.join("index"), &tmp);
    let env: [(&str, &OsStr); 5] = [
        ("GIT_INDEX_FILE", tmp.as_os_str()),
        // Checkpoints are internal: don't depend on user.name / user.email being configured.
        ("GIT_AUTHOR_NAME", OsStr::new("Strand")),
        ("GIT_AUTHOR_EMAIL", OsStr::new("strand@localhost")),
        ("GIT_COMMITTER_NAME", OsStr::new("Strand")),
        ("GIT_COMMITTER_EMAIL", OsStr::new("strand@localhost")),
    ];
    let result = (|| {
        git_write_env(workdir, &["add", "-A"], None, &env)?;
        let tree = git_write_env(workdir, &["write-tree"], None, &env)?;
        let head = git(workdir, &["rev-parse", "-q", "--verify", "HEAD"], &[1])?;
        let mut args = vec!["commit-tree", tree.trim(), "-m", label];
        if !head.trim().is_empty() {
            args.extend(["-p", head.trim()]);
        }
        let id = git_write_env(workdir, &args, None, &env)?.trim().to_string();
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or_default();
        git_write(workdir, &["update-ref", &format!("{PREFIX}{nanos}"), &id], None)?;
        Ok(id)
    })();
    let _ = fs::remove_file(&tmp);
    prune(workdir)?;
    result
}

fn list(workdir: &Path) -> Result<Vec<(String, Checkpoint)>, CoreError> {
    let out = git(
        workdir,
        &["for-each-ref", "--sort=-refname", "--format=%(refname)%09%(objectname)%09%(creatordate:unix)%09%(subject)", PREFIX],
        &[],
    )?;
    Ok(out
        .lines()
        .filter_map(|l| {
            let mut f = l.splitn(4, '\t');
            let (r, id, time, label) = (f.next()?, f.next()?, f.next()?, f.next().unwrap_or(""));
            Some((r.to_string(), Checkpoint { id: id.into(), label: label.into(), time: time.parse().unwrap_or(0) }))
        })
        .collect())
}

fn prune(workdir: &Path) -> Result<(), CoreError> {
    for (r, _) in list(workdir)?.into_iter().skip(KEEP) {
        git_write(workdir, &["update-ref", "-d", &r], None)?;
    }
    Ok(())
}

#[uniffi::export]
impl RepoHandle {
    /// Newest first.
    pub fn checkpoints(&self) -> Result<Vec<Checkpoint>, CoreError> {
        Ok(list(&self.workdir_path()?)?.into_iter().map(|(_, c)| c).collect())
    }

    /// Snapshots the working tree. Changes nothing, so it is not an undoable operation.
    pub fn create_checkpoint(&self, label: String) -> Result<Checkpoint, CoreError> {
        let _guard = self.write_lock.lock().unwrap_or_else(|e| e.into_inner());
        let dir = self.workdir_path()?;
        let id = snapshot(&dir, &self.git_dir_path(), &label)?;
        list(&dir)?.into_iter().map(|(_, c)| c).find(|c| c.id == id).ok_or_else(|| CoreError::Git { msg: "checkpoint not found".into() })
    }

    /// Makes the working tree match checkpoint `id` (the index is untouched). Undoable:
    /// the current state is snapshotted first.
    pub fn restore_checkpoint(&self, id: String) -> Result<(), CoreError> {
        let git_dir = self.git_dir_path();
        self.mutate("Restore Checkpoint", |dir| {
            let before = snapshot(dir, &git_dir, "Before restoring checkpoint")?;
            git_write(dir, &["restore", &format!("--source={id}"), "--worktree", "--", "."], None)?;
            let mut undo = vec![argv(&["restore", &format!("--source={before}"), "--worktree", "--", "."])];
            // Files the restore brought back that didn't exist before: untracked ones need `clean`.
            let added = git(dir, &["diff", "--name-only", "--no-renames", "--diff-filter=A", &before, &id], &[])?;
            if !added.trim().is_empty() {
                let mut clean = argv(&["clean", "-f", "-q", "--"]);
                clean.extend(added.lines().map(String::from));
                undo.push(clean);
            }
            Ok(undo)
        })
    }
}
