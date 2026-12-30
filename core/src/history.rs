//! One commit's details, files and per-file diffs. Diffs come from the git CLI (see ops.rs) and
//! compare against the first parent, so merges show what they brought into the branch.

use std::{collections::HashMap, path::Path, sync::atomic::Ordering};

use gix::ObjectId;

use crate::{
    CoreError, RepoHandle,
    diff::{self, FileDiff},
    ops::git,
    repo::{ChangeKind, LogRow, LogScope, ref_names, tips},
    text::{Text, contains, fold},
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
        let text = Text::new(&commit.data);
        let (author, committer) = (text.signature("author"), text.signature("committer"));
        Ok(CommitDetail {
            id: oid.to_string(),
            parents: commit.parent_ids().map(|p| p.to_string()).collect(),
            author: text.decode(author.name).into_owned(),
            email: text.decode(author.email).into_owned(),
            author_time: author.time,
            committer: text.decode(committer.name).into_owned(),
            commit_time: committer.time,
            message: text.message().trim_end().to_string(),
            refs: ref_names(&r)?.remove(&oid).unwrap_or_default(),
        })
    }

    /// Files changed by a commit, against its first parent (everything, for a root commit).
    pub fn commit_files(&self, id: String) -> Result<Vec<FileChange>, CoreError> {
        let dir = self.workdir_path()?;
        if let Some(p) = self.first_parent(&id)? {
            return changes_between(&dir, &p, &id);
        }
        Ok(parse_changes(&git(&dir, &["diff-tree", "-r", "-M", "-z", "--raw", "--numstat", "--no-commit-id", "--root", &id], &[])?))
    }

    /// Diff of one file from `commit_files`.
    pub fn commit_file_diff(&self, id: String, file: FileChange) -> Result<FileDiff, CoreError> {
        let dir = self.workdir_path()?;
        if let Some(p) = self.first_parent(&id)? {
            return file_diff_between(&dir, &p, &id, &file);
        }
        let mut args = vec!["show", "--format=", "--no-ext-diff", "--no-textconv", &id, "--", &file.path];
        args.extend(file.old_path.as_deref());
        Ok(diff::parse(&git(&dir, &args, &[])?))
    }
}

/// Files that differ between two commits or trees.
pub(crate) fn changes_between(dir: &Path, from: &str, to: &str) -> Result<Vec<FileChange>, CoreError> {
    Ok(parse_changes(&git(dir, &["diff-tree", "-r", "-M", "-z", "--raw", "--numstat", from, to], &[])?))
}

/// Diff of one file from `changes_between`.
pub(crate) fn file_diff_between(dir: &Path, from: &str, to: &str, file: &FileChange) -> Result<FileDiff, CoreError> {
    let mut args = vec!["diff", "--no-ext-diff", "--no-textconv", "-M", from, to, "--", &file.path];
    args.extend(file.old_path.as_deref());
    Ok(diff::parse(&git(dir, &args, &[])?))
}

/// Commits per round of a search: a stale search stops within one, and one round is enough work
/// to share between threads.
const SEARCH_BATCH: usize = 4096;

/// What a search looks for: `needle` is folded, `field` None means every field.
struct Needle<'a> {
    field: Option<&'a str>,
    needle: &'a str,
    /// The query as typed, folded: a message can itself begin with "author:".
    whole: &'a str,
    /// The beginnings of hashes: hex, anything else cannot match one. Several after `sha:`.
    shas: Vec<&'a str>,
}

impl Needle<'_> {
    fn wants(&self, f: &str) -> bool {
        self.field.is_none_or(|x| x == f)
    }

    fn position(&self, id: &str) -> Option<usize> {
        self.shas.iter().position(|sha| id.starts_with(sha))
    }
}

/// A row of a list that isn't the history itself: without a graph.
pub(crate) fn plain_row(text: &Text, id: ObjectId, refs: Option<&Vec<String>>, head: Option<ObjectId>) -> LogRow {
    let author = text.signature("author");
    LogRow {
        id: id.to_string(),
        summary: text.summary(),
        author: text.decode(author.name).into_owned(),
        time: author.time,
        refs: refs.cloned().unwrap_or_default(),
        is_head: head == Some(id),
        col: 0,
        top: Vec::new(),
        bottom: Vec::new(),
        fold: None,
    }
}

/// The matches among `ids`, in order. Runs on one thread of `search_commits`.
fn scan(
    r: &gix::Repository,
    ids: &[ObjectId],
    q: &Needle,
    refs: &HashMap<ObjectId, Vec<String>>,
    head: Option<ObjectId>,
) -> Result<Vec<LogRow>, CoreError> {
    let mut rows = Vec::new();
    for &id in ids {
        let commit = r.find_commit(id).map_err(CoreError::git)?;
        let names = refs.get(&id);
        let text = Text::new(&commit.data);
        let author = text.signature("author");
        let has = |part: &[u8], needle: &str| contains(part, needle, || text.decode(part).into_owned());
        let hit = (!q.shas.is_empty() && q.position(&id.to_string()).is_some())
            || (q.wants("branch") && names.is_some_and(|ns| ns.iter().any(|n| contains(n.as_bytes(), q.needle, || n.clone()))))
            || (q.wants("msg") && has(text.raw_message(), q.needle))
            || (q.wants("author") && (has(author.name, q.needle) || has(author.email, q.needle)))
            || (q.field.is_some() && has(text.raw_message(), q.whole));
        if !hit {
            continue;
        }
        rows.push(plain_row(&text, id, names, head));
    }
    Ok(rows)
}

#[uniffi::export]
impl RepoHandle {
    /// Commits matching `query`, newest first in topo order, at most `limit`. Case-insensitive,
    /// and a line break counts as a space; plain words match the hash prefix, author name or email, the whole message, or a branch or
    /// tag on the commit. `sha:`, `author:`, `msg:` and `branch:` limit it to one field.
    /// `sha:` takes several hashes, separated by spaces or commas, and lists the commits in that order.
    /// Rows carry no graph (col 0, no edges).
    /// A newer search, or `cancel_search`, stops this one: it returns no rows.
    // ponytail: walks the whole history per query (on all cores); index messages if it gets slow on huge repos.
    pub fn search_commits(&self, query: String, scope: LogScope, limit: u32) -> Result<Vec<LogRow>, CoreError> {
        let mine = self.search_generation.fetch_add(1, Ordering::SeqCst) + 1;
        let stale = || self.search_generation.load(Ordering::SeqCst) != mine;
        let (field, needle) = match query.split_once(':') {
            Some((f @ ("sha" | "author" | "msg" | "branch"), rest)) => (Some(f), fold(rest.trim())),
            _ => (None, fold(query.trim())),
        };
        let whole = fold(query.trim());
        let r = self.repo.to_thread_local();
        let tips = tips(&r, &scope)?;
        if needle.is_empty() || tips.is_empty() {
            return Ok(Vec::new());
        }
        let head = r.head_id().ok().map(|id| id.detach());
        let refs = ref_names(&r)?;
        // Copied out, so that the mutex is free for log() while this search reads commits.
        let ids = self.with_history(&r, tips, |h| h.ids())?;
        let hex = |s: &&str| !s.is_empty() && s.bytes().all(|b| b.is_ascii_hexdigit());
        let shas: Vec<&str> = match field {
            Some("sha") => needle.split([' ', ',']).filter(hex).collect(),
            None => Some(needle.as_str()).filter(hex).into_iter().collect(),
            _ => vec![],
        };
        let (q, refs) = (&Needle { field, shas, needle: &needle, whole: &whole }, &refs);
        // Reading the commits is the cost: each batch of ids is split into slices for one thread
        // each, and the slices' matches are joined in order.
        let threads = std::thread::available_parallelism().map_or(1, |n| n.get());
        let mut repos: Vec<_> = (0..threads).map(|_| self.repo.to_thread_local()).collect();
        let mut rows = Vec::new();
        'history: for batch in ids.chunks(SEARCH_BATCH) {
            let parts = std::thread::scope(|s| {
                let jobs: Vec<_> = batch
                    .chunks(batch.len().div_ceil(threads))
                    .zip(&mut repos)
                    .map(|(c, r)| s.spawn(move || scan(r, c, q, refs, head)))
                    .collect();
                jobs.into_iter().map(|j| j.join().expect("search thread panicked")).collect::<Result<Vec<_>, _>>()
            })?;
            if stale() {
                return Ok(Vec::new());
            }
            for row in parts.into_iter().flatten() {
                rows.push(row);
                if rows.len() == limit as usize {
                    break 'history;
                }
            }
        }
        if q.shas.len() > 1 {
            rows.sort_by_key(|row| q.position(&row.id).unwrap_or(usize::MAX));
        }
        Ok(rows)
    }

    /// Stops the running `search_commits`, if any (the search field was cleared, or another
    /// repository opened).
    pub fn cancel_search(&self) {
        self.search_generation.fetch_add(1, Ordering::SeqCst);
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
