//! Read side: gix, except diffs (git CLI, see ops.rs). Writes go through the `git` CLI.

use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
};

use gix::{
    ObjectId,
    status::{UntrackedFiles, index_worktree::iter::Summary},
    traverse::commit::topo,
};

use crate::{
    CoreError,
    diff::{self, FileDiff},
    graph::Lanes,
    ops::git,
    watch::{self, RepoObserver},
};

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ChangeKind {
    Added,
    Modified,
    Deleted,
    Renamed,
    TypeChange,
    Untracked,
    Conflicted,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ChangeRow {
    pub path: String,
    pub kind: ChangeKind,
    /// true = HEAD↔index (staged), false = index↔worktree.
    pub staged: bool,
    /// Changed line counts; None for binary and untracked files.
    pub added: Option<u32>,
    pub removed: Option<u32>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct Edge {
    pub from: u32,
    pub to: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct LogRow {
    pub id: String,
    pub summary: String,
    pub author: String,
    /// Seconds since the Unix epoch.
    pub time: i64,
    /// Short ref names pointing at this commit (branches, remotes, tags).
    pub refs: Vec<String>,
    pub is_head: bool,
    /// Graph: node column plus edges in the top and bottom half of the row (see graph.rs).
    pub col: u32,
    pub top: Vec<Edge>,
    pub bottom: Vec<Edge>,
}

/// Which commits the history shows.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum LogScope {
    /// Every branch, remote branch and tag.
    All,
    /// Local branches and tags; no remote branches.
    Local,
    /// Only what HEAD can reach.
    Current,
}

#[derive(uniffi::Object)]
pub struct RepoHandle {
    pub(crate) repo: gix::ThreadSafeRepository,
    watcher: Mutex<Option<watch::Watcher>>,
    /// Serializes this app's own writes (see write.rs).
    pub(crate) write_lock: Mutex<()>,
}

#[uniffi::export]
impl RepoHandle {
    #[uniffi::constructor]
    pub fn open(path: String) -> Result<Arc<Self>, CoreError> {
        let repo = gix::ThreadSafeRepository::discover(&path).map_err(CoreError::git)?;
        Ok(Arc::new(Self { repo, watcher: Mutex::new(None), write_lock: Mutex::new(()) }))
    }

    pub fn workdir(&self) -> String {
        let r = self.repo.to_thread_local();
        r.workdir().unwrap_or(r.git_dir()).display().to_string()
    }

    /// Calls `observer` (from a background thread) whenever the repository changes on disk.
    /// Replaces any previous observer; stops when this handle is dropped.
    pub fn watch(&self, observer: Arc<dyn RepoObserver>) -> Result<(), CoreError> {
        let w = watch::start(self.repo.clone(), observer)?;
        *self.watcher.lock().unwrap_or_else(|e| e.into_inner()) = Some(w);
        Ok(())
    }

    /// Diff of one row from `status()`: index↔HEAD when staged, worktree↔index otherwise.
    pub fn diff_file(&self, row: ChangeRow) -> Result<FileDiff, CoreError> {
        let r = self.repo.to_thread_local();
        let dir = r.workdir().ok_or_else(|| CoreError::Git { msg: "bare repository".into() })?;
        let out = match (row.staged, row.kind) {
            (false, ChangeKind::Untracked) => git(dir, &["diff", "--no-index", "--", "/dev/null", &row.path], &[1])?,
            (staged, _) => {
                let mut args = vec!["diff", "--no-ext-diff", "--no-textconv"];
                if staged {
                    args.push("--cached");
                }
                args.extend(["--", &row.path]);
                git(dir, &args, &[])?
            }
        };
        Ok(diff::parse(&out))
    }

    /// Short branch name, or abbreviated commit id when detached.
    pub fn head_name(&self) -> Result<String, CoreError> {
        let r = self.repo.to_thread_local();
        if let Some(name) = r.head_name().map_err(CoreError::git)? {
            return Ok(name.shorten().to_string());
        }
        Ok(r.head_id().map_err(CoreError::git)?.shorten_or_id().to_string())
    }

    /// Staged rows first, then worktree rows; each group sorted by path.
    pub fn status(&self) -> Result<Vec<ChangeRow>, CoreError> {
        let r = self.repo.to_thread_local();
        let iter = r
            .status(gix::progress::Discard)
            .map_err(CoreError::git)?
            .untracked_files(UntrackedFiles::Files)
            .into_iter(None)
            .map_err(CoreError::git)?;

        let mut rows = Vec::new();
        for item in iter {
            let row = match item.map_err(CoreError::git)? {
                gix::status::Item::IndexWorktree(i) => {
                    let Some(s) = i.summary() else { continue };
                    let kind = match s {
                        Summary::Added => ChangeKind::Untracked,
                        Summary::Removed => ChangeKind::Deleted,
                        Summary::Modified => ChangeKind::Modified,
                        Summary::TypeChange => ChangeKind::TypeChange,
                        Summary::Renamed | Summary::Copied => ChangeKind::Renamed,
                        Summary::IntentToAdd => ChangeKind::Added,
                        Summary::Conflict => ChangeKind::Conflicted,
                    };
                    ChangeRow { path: i.rela_path().to_string(), kind, staged: false, added: None, removed: None }
                }
                gix::status::Item::TreeIndex(c) => {
                    use gix::diff::index::ChangeRef::*;
                    let kind = match &c {
                        Addition { .. } => ChangeKind::Added,
                        Deletion { .. } => ChangeKind::Deleted,
                        Modification { .. } => ChangeKind::Modified,
                        Rewrite { .. } => ChangeKind::Renamed,
                    };
                    ChangeRow { path: c.location().to_string(), kind, staged: true, added: None, removed: None }
                }
            };
            rows.push(row);
        }
        rows.sort_by(|a, b| b.staged.cmp(&a.staged).then_with(|| a.path.cmp(&b.path)));
        if let Some(dir) = r.workdir() {
            // Untracked rows have no counts: skip a side with nothing else, and run the two together.
            let wants = |staged| rows.iter().any(|r| r.staged == staged && (staged || r.kind != ChangeKind::Untracked));
            // Unstaged: ask only about the rows' paths, else git stats the whole tree again (the staged
            // side needs no limit: it never touches the tree, and a rename needs both of its paths).
            let paths: Vec<&str> =
                rows.iter().filter(|r| !r.staged && r.kind != ChangeKind::Untracked).map(|r| r.path.as_str()).collect();
            let limit = paths.iter().map(|p| p.len() + 1).sum::<usize>() < 100_000
                && !paths.iter().any(|p| p.contains('\u{FFFD}'))
                && !rows.iter().any(|r| !r.staged && r.kind == ChangeKind::Renamed);
            let numstat = |staged: bool| -> HashMap<String, (Option<u32>, Option<u32>)> {
                let mut args = vec!["diff", "--numstat", "-z"];
                if staged {
                    args.push("--cached");
                } else if limit {
                    args.push("--");
                    args.extend(&paths);
                }
                // A failing call (e.g. unborn HEAD) means no counts.
                let out = if wants(staged) { git(dir, &args, &[]).unwrap_or_default() } else { String::new() };
                crate::history::parse_changes(&out).into_iter().map(|c| (c.path, (c.added, c.removed))).collect()
            };
            let (staged, unstaged) = std::thread::scope(|s| {
                let staged = s.spawn(|| numstat(true));
                let unstaged = numstat(false);
                (staged.join().unwrap_or_default(), unstaged)
            });
            for (is_staged, counts) in [(true, staged), (false, unstaged)] {
                for row in rows.iter_mut().filter(|r| r.staged == is_staged) {
                    if let Some(&(a, d)) = counts.get(&row.path) {
                        (row.added, row.removed) = (a, d);
                    }
                }
            }
        }
        Ok(rows)
    }

    /// History in topo order, rows `skip..skip+limit`, from HEAD and the refs `scope` includes.
    // ponytail: re-walks from the tips each page (O(skip)); cache lane state per page if deep scrolling gets slow.
    pub fn log(&self, skip: u32, limit: u32, scope: LogScope) -> Result<Vec<LogRow>, CoreError> {
        let r = self.repo.to_thread_local();
        let head = r.head_id().ok().map(|id| id.detach());
        let mut refs = ref_names(&r)?;
        let tips = tips(&r, scope)?;
        if tips.is_empty() {
            return Ok(Vec::new()); // unborn repository
        }

        let walk = topo::Builder::from_iters(&r.objects, tips, None::<Vec<ObjectId>>)
            .with_commit_graph(r.commit_graph_if_enabled().ok().flatten())
            .sorting(topo::Sorting::TopoOrder)
            .build()
            .map_err(CoreError::git)?;

        let edges = |v: Vec<(u32, u32)>| v.into_iter().map(|(from, to)| Edge { from, to }).collect();
        let mut lanes = Lanes::default();
        let mut rows = Vec::new();
        for (n, info) in walk.enumerate() {
            let info = info.map_err(CoreError::git)?;
            let g = lanes.push(&info.id, &info.parent_ids);
            if n < skip as usize {
                continue;
            }
            if rows.len() == limit as usize {
                break;
            }
            let commit = r.find_commit(info.id).map_err(CoreError::git)?;
            let author = commit.author().map_err(CoreError::git)?;
            rows.push(LogRow {
                id: info.id.to_string(),
                summary: commit.message().map_err(CoreError::git)?.summary().to_string(),
                author: author.name.to_string(),
                time: author.time().map(|t| t.seconds).unwrap_or_default(),
                refs: refs.remove(&info.id).unwrap_or_default(),
                is_head: head == Some(info.id),
                col: g.col,
                top: edges(g.top),
                bottom: edges(g.bottom),
            });
        }
        Ok(rows)
    }
}

/// Refs the history never shows: origin/HEAD repeats origin/main, refs/otto/ are Otto's own
/// checkpoints, kept for undo, and stashes have a list of their own.
fn hidden(full_name: &str) -> bool {
    full_name.ends_with("/HEAD") || full_name.starts_with("refs/otto/") || full_name == "refs/stash"
}

/// Short names of the branches, remotes and tags pointing at each commit.
pub(crate) fn ref_names(r: &gix::Repository) -> Result<HashMap<ObjectId, Vec<String>>, CoreError> {
    let mut refs: HashMap<ObjectId, Vec<String>> = HashMap::new();
    for mut reference in r.references().map_err(CoreError::git)?.all().map_err(CoreError::git)?.flatten() {
        if hidden(&reference.name().as_bstr().to_string()) {
            continue;
        }
        let name = reference.name().shorten().to_string();
        if let Ok(commit) = reference.peel_to_commit() {
            refs.entry(commit.id).or_default().push(name);
        }
    }
    Ok(refs)
}

/// Where a history walk starts: HEAD first, then the refs `scope` includes sorted by full name.
/// The fixed order keeps the walk, and thus paging, stable.
pub(crate) fn tips(r: &gix::Repository, scope: LogScope) -> Result<Vec<ObjectId>, CoreError> {
    let mut tips: Vec<ObjectId> = r.head_id().ok().map(|id| id.detach()).into_iter().collect();
    if scope != LogScope::Current {
        let mut named: Vec<(String, ObjectId)> = Vec::new();
        for mut reference in r.references().map_err(CoreError::git)?.all().map_err(CoreError::git)?.flatten() {
            let full = reference.name().as_bstr().to_string();
            if hidden(&full) || (scope == LogScope::Local && full.starts_with("refs/remotes/")) {
                continue;
            }
            if let Ok(commit) = reference.peel_to_commit() {
                named.push((full, commit.id));
            }
        }
        named.sort();
        tips.extend(named.into_iter().map(|(_, id)| id));
    }
    let mut seen = std::collections::HashSet::new();
    tips.retain(|id| seen.insert(*id));
    Ok(tips)
}
