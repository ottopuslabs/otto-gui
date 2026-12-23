//! Checkpoints: full working-tree snapshots (tracked + untracked, minus ignored) stored as commits
//! under refs/otto/checkpoints/*. Taken without touching the real index or the working tree,
//! so they are safe while an agent is working. Discard takes one automatically.

use std::{
    ffi::OsStr,
    fs,
    path::Path,
    process,
    sync::atomic::{AtomicU64, Ordering},
    time::{SystemTime, UNIX_EPOCH},
};

use crate::{
    CoreError, RepoHandle,
    diff::FileDiff,
    history::{FileChange, changes_between, file_diff_between},
    ops::{git, git_write, git_write_env},
    write::argv,
};

const PREFIX: &str = "refs/otto/checkpoints/";
const KEEP: usize = 50;
/// In a checkpoint's message, the branch it was taken on. Those of Otto 0.4 and older don't have it.
const BRANCH: &str = "Branch: ";

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct Checkpoint {
    pub id: String,
    pub label: String,
    /// Seconds since the Unix epoch.
    pub time: i64,
    /// Taken by Otto itself, before something that could lose work.
    pub automatic: bool,
}

/// The working tree now, against a checkpoint.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct CheckpointChanges {
    /// The working tree as it was compared, for `checkpoint_file_diff`.
    pub tree: String,
    /// Changed since, committed or not, new files included.
    pub files: Vec<FileChange>,
    /// Commits made since on the branch; 0 when another one is checked out.
    pub commits: u32,
    /// The branch the checkpoint was taken on, when another one is checked out now: the changes are
    /// then also the difference between the two.
    pub taken_on: Option<String>,
}

/// Writes the working tree (tracked + untracked, minus ignored) as a tree object, through an index of
/// its own, and returns the tree's id.
fn write_tree(workdir: &Path, git_dir: &Path) -> Result<String, CoreError> {
    // A name per call: a comparison refreshes while a checkpoint is taken, maybe from another window.
    static CALLS: AtomicU64 = AtomicU64::new(0);
    let name = format!("checkpoint-{}-{}.index", process::id(), CALLS.fetch_add(1, Ordering::Relaxed));
    let tmp = git_dir.join("otto").join(name);
    fs::create_dir_all(tmp.parent().unwrap()).map_err(|e| CoreError::Git { msg: format!("checkpoint: {e}") })?;
    // Start from the real index so unchanged files are not re-hashed.
    let _ = fs::copy(git_dir.join("index"), &tmp);
    let env = [("GIT_INDEX_FILE", tmp.as_os_str())];
    let tree = git_write_env(workdir, &["add", "-A"], None, &env).and_then(|_| git_write_env(workdir, &["write-tree"], None, &env));
    let _ = fs::remove_file(&tmp);
    Ok(tree?.trim().to_string())
}

/// Full name of the checked-out branch; empty when HEAD is detached.
fn branch(workdir: &Path) -> Result<String, CoreError> {
    Ok(git(workdir, &["symbolic-ref", "-q", "HEAD"], &[1])?.trim().to_string())
}

/// Snapshots the working tree into a checkpoint commit and returns its id.
pub(crate) fn snapshot(workdir: &Path, git_dir: &Path, label: &str) -> Result<String, CoreError> {
    let tree = write_tree(workdir, git_dir)?;
    // Checkpoints are internal: don't depend on user.name / user.email being configured.
    let env = [
        ("GIT_AUTHOR_NAME", OsStr::new("Otto")),
        ("GIT_AUTHOR_EMAIL", OsStr::new("otto@localhost")),
        ("GIT_COMMITTER_NAME", OsStr::new("Otto")),
        ("GIT_COMMITTER_EMAIL", OsStr::new("otto@localhost")),
    ];
    let head = git(workdir, &["rev-parse", "-q", "--verify", "HEAD"], &[1])?;
    let on = format!("{BRANCH}{}", branch(workdir)?);
    let mut args = vec!["commit-tree", &tree, "-m", label, "-m", &on];
    if !head.trim().is_empty() {
        args.extend(["-p", head.trim()]);
    }
    let id = git_write_env(workdir, &args, None, &env)?.trim().to_string();
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or_default();
    git_write(workdir, &["update-ref", &format!("{PREFIX}{nanos}"), &id], None)?;
    prune(workdir)?;
    Ok(id)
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
            Some((r.to_string(), Checkpoint {
                id: id.into(),
                label: label.into(),
                time: time.parse().unwrap_or(0),
                // Every snapshot() before an operation is named so; the user's have a time for a name.
                automatic: label.starts_with("Before "),
            }))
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

    /// What changed since checkpoint `id`, whether it was committed meanwhile or not. Touches neither
    /// the index nor the working tree.
    // ponytail: each call leaves the changed files' content as loose objects, as a checkpoint does, until git gc.
    pub fn checkpoint_changes(&self, id: String) -> Result<CheckpointChanges, CoreError> {
        let dir = self.workdir_path()?;
        let tree = write_tree(&dir, &self.git_dir_path())?;
        let files = changes_between(&dir, &id, &tree)?;
        let message = git(&dir, &["show", "-s", "--format=%b", &id], &[])?;
        let now = branch(&dir)?;
        let taken_on = message.lines().find_map(|l| l.strip_prefix(BRANCH)).map(str::trim).filter(|b| !b.is_empty() && *b != now);
        let verify = |rev: &str| git(&dir, &["rev-parse", "-q", "--verify", rev], &[1]).map(|s| s.trim().to_string());
        let (parent, head) = (verify(&format!("{id}^"))?, verify("HEAD")?);
        let commits = if head.is_empty() || taken_on.is_some() {
            0
        } else {
            let range = if parent.is_empty() { head } else { format!("{parent}..{head}") };
            git(&dir, &["rev-list", "--count", &range], &[])?.trim().parse().unwrap_or(0)
        };
        let taken_on = taken_on.map(|b| b.strip_prefix("refs/heads/").unwrap_or(b).to_string());
        Ok(CheckpointChanges { tree, files, commits, taken_on })
    }

    /// Diff of one file from `checkpoint_changes`, which also gave `tree`.
    pub fn checkpoint_file_diff(&self, id: String, tree: String, file: FileChange) -> Result<FileDiff, CoreError> {
        file_diff_between(&self.workdir_path()?, &id, &tree, &file)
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
