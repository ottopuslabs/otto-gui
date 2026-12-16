//! Stashes: changes set aside, and brought back later. They are git's own (`git stash`), so other
//! tools see the same list. A stash is addressed by its commit id: `stash@{n}` shifts whenever an
//! agent or a terminal stashes something.

use std::{ffi::OsStr, path::Path};

use crate::{
    CoreError, RepoHandle,
    checkpoint::snapshot,
    diff::FileDiff,
    history::FileChange,
    ops::{git, git_write, git_write_env},
    rewrite::{index_tree, tree_undo},
    write::argv,
};

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct StashRow {
    pub id: String,
    pub message: String,
    /// Where the changes were made; empty when git doesn't say.
    pub branch: String,
    /// Seconds since the Unix epoch.
    pub time: i64,
}

/// Position, id, time and git's own description, newest first.
fn list(dir: &Path) -> Result<Vec<(usize, String, i64, String)>, CoreError> {
    let out = git(dir, &["stash", "list", "-z", "--format=%H%x1f%ct%x1f%gs"], &[])?;
    Ok(out
        .split('\0')
        .filter_map(|l| {
            let mut f = l.splitn(3, '\u{1f}');
            Some((f.next()?.trim().to_string(), f.next()?.parse().unwrap_or(0), f.next()?.to_string()))
        })
        .enumerate()
        .map(|(i, (id, time, text))| (i, id, time, text))
        .collect())
}

/// The stash's current position and description.
fn find(dir: &Path, id: &str) -> Result<(String, String), CoreError> {
    list(dir)?
        .into_iter()
        .find(|s| s.1 == id)
        .map(|s| (format!("stash@{{{}}}", s.0), s.3))
        .ok_or_else(|| CoreError::Git { msg: "This stash is gone: it was applied or deleted elsewhere".into() })
}

/// "On main: fix login" → ("main", "fix login"); "WIP on main: 1a2b3c4 subject" → ("main", "WIP: subject").
fn describe(text: &str) -> (String, String) {
    let parsed = |rest: &str| rest.split_once(": ").map(|(b, m)| (b.to_string(), m.to_string()));
    if let Some((branch, commit)) = text.strip_prefix("WIP on ").and_then(parsed) {
        let subject = commit.split_once(' ').map_or(commit.as_str(), |(_, s)| s);
        return (branch, format!("WIP: {subject}"));
    }
    text.strip_prefix("On ").and_then(parsed).unwrap_or_else(|| (String::new(), text.to_string()))
}

impl RepoHandle {
    /// git keeps a stash's untracked files in a commit of their own, its third parent.
    fn stash_untracked(&self, id: &str) -> Result<Option<String>, CoreError> {
        let out = git(&self.workdir_path()?, &["rev-parse", "-q", "--verify", &format!("{id}^3")], &[1])?;
        Ok(Some(out.trim().to_string()).filter(|s| !s.is_empty()))
    }
}

#[uniffi::export]
impl RepoHandle {
    /// Newest first.
    pub fn stashes(&self) -> Result<Vec<StashRow>, CoreError> {
        Ok(list(&self.workdir_path()?)?
            .into_iter()
            .map(|(_, id, time, text)| {
                let (branch, message) = describe(&text);
                StashRow { id, message, branch, time }
            })
            .collect())
    }

    /// Sets changes aside, staged and untracked ones included: those in `paths`, or all of them when
    /// it is empty. Undo brings them back.
    pub fn stash(&self, message: String, paths: Vec<String>) -> Result<(), CoreError> {
        self.mutate("Stash", |dir| {
            let top = |dir: &Path| git(dir, &["rev-parse", "-q", "--verify", "refs/stash"], &[1]).map(|s| s.trim().to_string());
            let before = top(dir)?;
            let mut args = vec!["stash", "push", "-q", "--include-untracked"];
            if !message.trim().is_empty() {
                args.extend(["-m", message.trim()]);
            }
            args.push("--");
            args.extend(paths.iter().map(String::as_str));
            // To clear everything git runs itself with the pattern ":/", which literal paths would break.
            let literal = OsStr::new(if paths.is_empty() { "0" } else { "1" });
            git_write_env(dir, &args, None, &[("GIT_LITERAL_PATHSPECS", literal)])?;
            let id = top(dir)?;
            if id == before {
                return Err(CoreError::Git { msg: "There are no changes to stash".into() });
            }
            // Fails, and so undoes nothing, if something else was stashed on top since.
            Ok(vec![argv(&["diff", "--quiet", &id, "refs/stash"]), argv(&["stash", "pop", "-q", "--index"])])
        })
    }

    /// Files in a stash, untracked ones included.
    pub fn stash_files(&self, id: String) -> Result<Vec<FileChange>, CoreError> {
        let mut files = self.commit_files(id.clone())?;
        if let Some(untracked) = self.stash_untracked(&id)? {
            files.extend(self.commit_files(untracked)?);
        }
        Ok(files)
    }

    /// Diff of one file from `stash_files`.
    pub fn stash_file_diff(&self, id: String, file: FileChange) -> Result<FileDiff, CoreError> {
        if let Some(untracked) = self.stash_untracked(&id)? {
            let here = git(&self.workdir_path()?, &["ls-tree", "--name-only", &untracked, "--", &file.path], &[])?;
            if !here.trim().is_empty() {
                return self.commit_file_diff(untracked, file);
            }
        }
        self.commit_file_diff(id, file)
    }

    /// Brings a stash's changes back, staged ones staged. With `pop` the stash is then removed, unless
    /// its changes conflict: the files then have markers to resolve and the stash stays.
    pub fn apply_stash(&self, id: String, pop: bool) -> Result<(), CoreError> {
        let git_dir = self.git_dir_path();
        let files = self.stash_files(id.clone())?;
        self.mutate(if pop { "Pop Stash" } else { "Apply Stash" }, |dir| {
            let (_, text) = find(dir, &id)?;
            let index = index_tree(dir)?;
            let cp = snapshot(dir, &git_dir, "Before applying a stash")?;
            let paths: Vec<&str> = files.iter().flat_map(|f| [Some(f.path.as_str()), f.old_path.as_deref()]).flatten().collect();
            let mut undo = tree_undo(dir, &cp, &index, &paths)?;

            // What was staged can't always be staged again on top of newer commits; the changes still can.
            let applied = git_write(dir, &["stash", "apply", "-q", "--index", &id], None)
                .or_else(|_| git_write(dir, &["stash", "apply", "-q", &id], None));
            if let Err(e) = applied {
                let conflicts = !git(dir, &["ls-files", "--unmerged"], &[])?.trim().is_empty();
                return if conflicts { Ok(undo) } else { Err(e) };
            }
            if pop {
                git_write(dir, &["stash", "drop", "-q", &find(dir, &id)?.0], None)?;
                undo.push(argv(&["stash", "store", "-q", "-m", &text, &id]));
            }
            Ok(undo)
        })
    }

    /// Deletes a stash. Undo puts it back, as the newest.
    pub fn drop_stash(&self, id: String) -> Result<(), CoreError> {
        self.mutate("Delete Stash", |dir| {
            let (name, text) = find(dir, &id)?;
            git_write(dir, &["stash", "drop", "-q", &name], None)?;
            Ok(vec![argv(&["stash", "store", "-q", "-m", &text, &id])])
        })
    }
}

#[cfg(test)]
mod tests {
    use super::describe;

    #[test]
    fn reads_gits_descriptions() {
        let d = |t: &str| describe(t);
        assert_eq!(d("On main: fix: login"), ("main".into(), "fix: login".into()));
        assert_eq!(d("WIP on feature/x: 1a2b3c4 Add a thing"), ("feature/x".into(), "WIP: Add a thing".into()));
        assert_eq!(d("stored by hand"), (String::new(), "stored by hand".into()));
    }
}
