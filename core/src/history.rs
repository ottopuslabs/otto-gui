//! One commit's details, files and per-file diffs. Diffs come from the git CLI (see ops.rs) and
//! compare against the first parent, so merges show what they brought into the branch.

use gix::{ObjectId, traverse::commit::topo};

use crate::{
    CoreError, RepoHandle,
    diff::{self, FileDiff},
    ops::git,
    repo::{ChangeKind, LogRow, LogScope, ref_names, tips},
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

#[uniffi::export]
impl RepoHandle {
    /// Commits matching `query`, newest first in topo order, at most `limit`. Case-insensitive;
    /// plain words match the hash prefix, author name or email, the whole message, or a branch or
    /// tag on the commit. `sha:`, `author:`, `msg:` and `branch:` limit it to one field.
    /// Rows carry no graph (col 0, no edges).
    // ponytail: walks the whole history per query; index messages if it gets slow on huge repos.
    pub fn search_commits(&self, query: String, scope: LogScope, limit: u32) -> Result<Vec<LogRow>, CoreError> {
        let (field, needle) = match query.split_once(':') {
            Some((f @ ("sha" | "author" | "msg" | "branch"), rest)) => (Some(f), rest.trim().to_lowercase()),
            _ => (None, query.trim().to_lowercase()),
        };
        let r = self.repo.to_thread_local();
        let tips = tips(&r, scope)?;
        if needle.is_empty() || tips.is_empty() {
            return Ok(Vec::new());
        }
        let head = r.head_id().ok().map(|id| id.detach());
        let mut refs = ref_names(&r)?;
        let walk = topo::Builder::from_iters(&r.objects, tips, None::<Vec<ObjectId>>)
            .with_commit_graph(r.commit_graph_if_enabled().ok().flatten())
            .sorting(topo::Sorting::TopoOrder)
            .build()
            .map_err(CoreError::git)?;
        let wants = |f: &str| field.is_none_or(|x| x == f);
        let mut rows = Vec::new();
        for info in walk {
            let info = info.map_err(CoreError::git)?;
            let commit = r.find_commit(info.id).map_err(CoreError::git)?;
            let author = commit.author().map_err(CoreError::git)?;
            let message = commit.message_raw_sloppy().to_string();
            let names = refs.get(&info.id);
            let hit = (wants("sha") && info.id.to_string().starts_with(&needle))
                || (wants("author") && (author.name.to_string().to_lowercase().contains(&needle)
                    || author.email.to_string().to_lowercase().contains(&needle)))
                || (wants("msg") && message.to_lowercase().contains(&needle))
                || (wants("branch") && names.is_some_and(|ns| ns.iter().any(|n| n.to_lowercase().contains(&needle))));
            if !hit {
                continue;
            }
            rows.push(LogRow {
                id: info.id.to_string(),
                summary: message.lines().next().unwrap_or("").to_string(),
                author: author.name.to_string(),
                time: author.time().map(|t| t.seconds).unwrap_or_default(),
                refs: refs.remove(&info.id).unwrap_or_default(),
                is_head: head == Some(info.id),
                col: 0,
                top: Vec::new(),
                bottom: Vec::new(),
            });
            if rows.len() == limit as usize {
                break;
            }
        }
        Ok(rows)
    }
}

impl RepoHandle {
    fn first_parent(&self, id: &str) -> Result<Option<String>, CoreError> {
        let r = self.repo.to_thread_local();
        let oid = gix::ObjectId::from_hex(id.as_bytes()).map_err(CoreError::git)?;
        let commit = r.find_commit(oid).map_err(CoreError::git)?;
        if crate::repo::shallow(&r).contains(&commit.id) {
            return Ok(None); // shown like a root commit, as git does
        }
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
