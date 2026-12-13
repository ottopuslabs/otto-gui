//! One commit's details, files and per-file diffs. Diffs come from the git CLI (see ops.rs) and
//! compare against the first parent, so merges show what they brought into the branch.

use crate::{
    CoreError, RepoHandle,
    diff::{self, FileDiff},
    ops::git,
    repo::{ChangeKind, ref_names},
};

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct CommitDetail {
    pub id: String,
    pub parents: Vec<String>,
    pub author: String,
    pub email: String,
    /// Seconds since the Unix epoch.
    pub author_time: i64,
    pub committer: String,
    pub commit_time: i64,
    /// Full message: summary, blank line, body.
    pub message: String,
    /// Branches, remotes and tags pointing at this commit.
    pub refs: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FileChange {
    pub path: String,
    /// Previous path of a renamed file.
    pub old_path: Option<String>,
    pub kind: ChangeKind,
    /// Changed line counts; None for binary files.
    pub added: Option<u32>,
    pub removed: Option<u32>,
}

#[uniffi::export]
impl RepoHandle {
    /// `id` is a full commit id, as in `LogRow::id`.
    pub fn commit_detail(&self, id: String) -> Result<CommitDetail, CoreError> {
        let r = self.repo.to_thread_local();
        let oid = gix::ObjectId::from_hex(id.as_bytes()).map_err(CoreError::git)?;
        let commit = r.find_commit(oid).map_err(CoreError::git)?;
        let author = commit.author().map_err(CoreError::git)?;
        let committer = commit.committer().map_err(CoreError::git)?;
        Ok(CommitDetail {
            id: oid.to_string(),
            parents: commit.parent_ids().map(|p| p.to_string()).collect(),
            author: author.name.to_string(),
            email: author.email.to_string(),
            author_time: author.time().map(|t| t.seconds).unwrap_or_default(),
            committer: committer.name.to_string(),
            commit_time: committer.time().map(|t| t.seconds).unwrap_or_default(),
            message: commit.message_raw_sloppy().to_string().trim_end().to_string(),
            refs: ref_names(&r)?.remove(&oid).unwrap_or_default(),
        })
    }

    /// Files changed by a commit, against its first parent (everything, for a root commit).
    pub fn commit_files(&self, id: String) -> Result<Vec<FileChange>, CoreError> {
        let dir = self.workdir_path()?;
        let mut args = vec!["diff-tree", "-r", "-M", "-z", "--raw", "--numstat", "--no-commit-id"];
        let parent = self.first_parent(&id)?;
        match &parent {
            Some(p) => args.push(p),
            None => args.push("--root"),
        }
        args.push(&id);
        Ok(parse_changes(&git(&dir, &args, &[])?))
    }

    /// Diff of one file from `commit_files`.
    pub fn commit_file_diff(&self, id: String, file: FileChange) -> Result<FileDiff, CoreError> {
        let dir = self.workdir_path()?;
        let mut paths = vec!["--", file.path.as_str()];
        paths.extend(file.old_path.as_deref());
        let out = match self.first_parent(&id)? {
            Some(p) => git(&dir, &[&["diff", "--no-ext-diff", "--no-textconv", "-M", &p, &id], &paths[..]].concat(), &[])?,
            None => git(&dir, &[&["show", "--format=", "--no-ext-diff", "--no-textconv", &id], &paths[..]].concat(), &[])?,
        };
        Ok(diff::parse(&out))
    }
}

impl RepoHandle {
    fn first_parent(&self, id: &str) -> Result<Option<String>, CoreError> {
        let r = self.repo.to_thread_local();
        let oid = gix::ObjectId::from_hex(id.as_bytes()).map_err(CoreError::git)?;
        let commit = r.find_commit(oid).map_err(CoreError::git)?;
        Ok(commit.parent_ids().next().map(|p| p.to_string()))
    }
}

/// Parses `-z` output of `--raw` and/or `--numstat` (as from `git diff-tree` or `git diff`) into
/// one entry per file. Numstat-only input yields entries with kind Modified.
pub(crate) fn parse_changes(out: &str) -> Vec<FileChange> {
    let mut files: Vec<FileChange> = Vec::new();
    let mut tokens = out.split('\0');
    while let Some(tok) = tokens.next() {
        let tok = tok.trim_start_matches('\n');
        if tok.is_empty() {
            continue;
        }
        if let Some(raw) = tok.strip_prefix(':') {
            // ":100644 100644 <old> <new> M" then path, or "R087" then old and new path.
            let status = raw.rsplit(' ').next().unwrap_or("");
            let (kind, two) = match status.chars().next() {
                Some('A') => (ChangeKind::Added, false),
                Some('D') => (ChangeKind::Deleted, false),
                Some('R') => (ChangeKind::Renamed, true),
                Some('C') => (ChangeKind::Added, true),
                Some('T') => (ChangeKind::TypeChange, false),
                Some('U') => (ChangeKind::Conflicted, false),
                _ => (ChangeKind::Modified, false),
            };
            let first = tokens.next().unwrap_or("").to_string();
            let (path, old_path) = if two { (tokens.next().unwrap_or("").to_string(), Some(first)) } else { (first, None) };
            files.push(FileChange { path, old_path, kind, added: None, removed: None });
        } else {
            // "added\tremoved\tpath", or "added\tremoved\t" followed by old and new path.
            let mut parts = tok.splitn(3, '\t');
            let (a, d, p) = (parts.next().unwrap_or(""), parts.next().unwrap_or(""), parts.next().unwrap_or(""));
            let (path, old_path) = if p.is_empty() {
                let old = tokens.next().unwrap_or("").to_string();
                (tokens.next().unwrap_or("").to_string(), Some(old))
            } else {
                (p.to_string(), None)
            };
            let (added, removed) = (a.parse().ok(), d.parse().ok());
            match files.iter_mut().find(|f| f.path == path) {
                Some(f) => (f.added, f.removed) = (added, removed),
                None => files.push(FileChange { path, old_path, kind: ChangeKind::Modified, added, removed }),
            }
        }
    }
    files
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_raw_and_numstat() {
        let out = ":100644 100644 aaa bbb M\0src/a.rs\0:000000 100644 000 ccc A\0new.txt\0\
                   :100644 100644 ddd eee R087\0old name.txt\0new name.txt\0:100644 000000 fff 000 D\0gone.bin\0\
                   3\t1\tsrc/a.rs\0" // numstat follows raw
            .to_string()
            + "1\t0\tnew.txt\0" + "2\t2\t\0old name.txt\0new name.txt\0" + "-\t-\tgone.bin\0";
        let f = parse_changes(&out);
        let row = |path: &str, old: Option<&str>, kind, added, removed| FileChange {
            path: path.into(), old_path: old.map(Into::into), kind, added, removed,
        };
        assert_eq!(
            f,
            vec![
                row("src/a.rs", None, ChangeKind::Modified, Some(3), Some(1)),
                row("new.txt", None, ChangeKind::Added, Some(1), Some(0)),
                row("new name.txt", Some("old name.txt"), ChangeKind::Renamed, Some(2), Some(2)),
                row("gone.bin", None, ChangeKind::Deleted, None, None),
            ]
        );
        // numstat alone (status counts)
        assert_eq!(parse_changes("4\t0\tx\0")[0].added, Some(4));
    }
}
