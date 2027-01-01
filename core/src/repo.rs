//! Read side: gix, except diffs (git CLI, see ops.rs). Writes go through the `git` CLI.

use std::{
    collections::{HashMap, HashSet},
    hash::{DefaultHasher, Hash, Hasher},
    sync::{Arc, Mutex, atomic::AtomicU64},
};

use gix::{
    ObjectId,
    status::{UntrackedFiles, index_worktree::iter::Summary},
};

use crate::{
    CoreError,
    diff::{self, FileDiff},
    ops::git,
    order::History,
    presence::Places,
    text::Text,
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

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct Edge {
    pub from: u32,
    pub to: u32,
    pub kind: EdgeKind,
}

/// What an edge's line stands for.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum EdgeKind {
    /// A commit's line to its parent.
    Parent,
    /// The working tree's line down to HEAD.
    Uncommitted,
    /// A folded merged branch, named by its first commit: its merge's line down to where it began.
    Folded { branch: String },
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
    /// The merged branch this commit is in, which `set_folds` can fold (named by its first commit).
    pub fold: Option<String>,
}

/// Which commits the history shows.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum LogScope {
    /// Every branch, remote branch and tag, and what other worktrees have checked out.
    All,
    /// The same without remote branches.
    Local,
    /// Only what HEAD can reach.
    Current,
    /// Only what one ref can reach, by its full name: a branch and a tag can share the short one. Or, by
    /// its id, the commit a worktree is on without a branch.
    /// Nothing once it is gone.
    Ref { name: String },
}

#[derive(uniffi::Object)]
pub struct RepoHandle {
    pub(crate) repo: gix::ThreadSafeRepository,
    watcher: Mutex<Option<watch::Watcher>>,
    /// Serializes this app's own writes (see write.rs).
    pub(crate) write_lock: Mutex<()>,
    /// What log() and search_commits() last walked, for the next call with the same tips. Two, the latest
    /// last: a search can look through another branch than the history shows.
    history: Mutex<Vec<History>>,
    /// What `set_folds` asked for: fold every merged branch, and the ones toggled from that.
    pub(crate) folds: Mutex<(bool, HashSet<ObjectId>)>,
    /// Bumped by every search and by `cancel_search`; a running search that sees a newer value stops.
    pub(crate) search_generation: AtomicU64,
    /// What `branch_places` last read (see presence.rs).
    pub(crate) places: Mutex<Places>,
}

#[uniffi::export]
impl RepoHandle {
    #[uniffi::constructor]
    pub fn open(path: String) -> Result<Arc<Self>, CoreError> {
        let repo = gix::ThreadSafeRepository::discover(&path).map_err(CoreError::git)?;
        let (history, search_generation) = (Mutex::new(Vec::new()), AtomicU64::new(0));
        let folds = Mutex::new((false, HashSet::new()));
        Ok(Arc::new(Self { repo, watcher: Mutex::new(None), write_lock: Mutex::new(()), history, folds, search_generation, places: Mutex::default() }))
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
    /// The walk is kept: until the tips change, a repeated call or the next page only reads the
    /// commits it returns.
    pub fn log(&self, skip: u32, limit: u32, scope: LogScope) -> Result<Vec<LogRow>, CoreError> {
        let r = self.repo.to_thread_local();
        let head = r.head_id().ok().map(|id| id.detach());
        let commits = ref_commits(&r)?;
        let tips = tips_of(&r, &commits, head, &scope);
        let mut refs = names_of(commits);
        let rows = self.with_history(&r, tips, |h| h.rows(skip as usize, limit as usize))?;

        rows.into_iter()
            .map(|g| {
                let id = g.id;
                let commit = r.find_commit(id).map_err(CoreError::git)?;
                let text = Text::new(&commit.data);
                let author = text.signature("author");
                Ok(LogRow {
                    id: id.to_string(),
                    summary: text.summary(),
                    author: text.decode(author.name).into_owned(),
                    time: author.time,
                    refs: refs.remove(&id).unwrap_or_default(),
                    is_head: head == Some(id),
                    col: g.col,
                    top: g.top,
                    bottom: g.bottom,
                    fold: g.fold.map(|f| f.to_string()),
                })
            })
            .collect()
    }

    /// Which merged branches log() shows as one line: with `all` every one except those in `toggled`,
    /// else only those in it. A branch is named by its first commit (`LogRow::fold`). The one HEAD
    /// is in stays open.
    pub fn set_folds(&self, all: bool, toggled: Vec<String>) {
        let toggled = toggled.iter().filter_map(|t| ObjectId::from_hex(t.as_bytes()).ok()).collect();
        *self.folds.lock().unwrap_or_else(|e| e.into_inner()) = (all, toggled);
    }

    /// The folded branch that hides commit `id` in the history of `scope`, if any: unfold it to show the commit.
    pub fn folded_into(&self, id: String, scope: LogScope) -> Result<Option<String>, CoreError> {
        let r = self.repo.to_thread_local();
        let id = ObjectId::from_hex(id.as_bytes()).map_err(CoreError::git)?;
        let tips = tips(&r, &scope)?;
        Ok(self.with_history(&r, tips, |h| h.folded_into(id))?.map(|f| f.to_string()))
    }

    /// The row of commit `id` in log(); None when it isn't in that history, or a folded branch hides it.
    pub fn log_position(&self, id: String, scope: LogScope) -> Result<Option<u32>, CoreError> {
        let r = self.repo.to_thread_local();
        let id = ObjectId::from_hex(id.as_bytes()).map_err(CoreError::git)?;
        let tips = tips(&r, &scope)?;
        self.with_history(&r, tips, |h| h.position(id))
    }

    /// Changes when HEAD or any ref does. While it stays the same, so do log(), tags() and checkpoints().
    pub fn refs_version(&self) -> Result<u64, CoreError> {
        let r = self.repo.to_thread_local();
        let mut version = DefaultHasher::new();
        r.head_name().map_err(CoreError::git)?.hash(&mut version);
        r.head_id().ok().map(|id| id.detach()).hash(&mut version);
        shallow(&r).hash(&mut version); // `fetch --unshallow` brings history without moving a ref
        detached_heads(&r).hash(&mut version);
        for reference in r.references().map_err(CoreError::git)?.all().map_err(CoreError::git)?.flatten() {
            reference.name().hash(&mut version);
            reference.target().hash(&mut version);
        }
        Ok(version.finish())
    }
}

/// The commits a shallow clone (`--depth`) ends at. They name parents that aren't in the repository.
pub(crate) fn shallow(r: &gix::Repository) -> Vec<ObjectId> {
    r.shallow_commits().ok().flatten().map(|c| c.iter().copied().collect()).unwrap_or_default()
}

impl RepoHandle {
    /// Runs `f` on the kept walk of `tips`, made first if there is none for them.
    pub(crate) fn with_history<T>(&self, r: &gix::Repository, tips: Vec<ObjectId>, f: impl FnOnce(&mut History) -> T) -> Result<T, CoreError> {
        let shallow = shallow(r);
        let head = r.head_id().ok().map(|id| id.detach());
        let (all, toggled) = self.folds.lock().unwrap_or_else(|e| e.into_inner()).clone();
        // Held during a walk, so that a second caller waits for it instead of doing the same.
        let mut kept = self.history.lock().unwrap_or_else(|e| e.into_inner());
        kept.retain(|h| h.shallow == shallow && h.head == head);
        let mut history = match kept.iter().position(|h| h.tips == tips) {
            Some(n) => kept.remove(n),
            None => History::new(r, tips, shallow, head)?,
        };
        history.fold(all, &toggled);
        let out = f(&mut history);
        if kept.len() > 1 {
            kept.remove(0);
        }
        kept.push(history);
        Ok(out)
    }
}

/// Refs the history never shows: origin/HEAD repeats origin/main, refs/otto/ are Otto's own
/// checkpoints, kept for undo, stashes have a list of their own, and refs/replace/ are stand-ins for
/// commits that are shown already.
fn hidden(full_name: &str) -> bool {
    full_name.starts_with("refs/remotes/") && full_name.ends_with("/HEAD")
        || full_name.starts_with("refs/otto/")
        || full_name.starts_with("refs/replace/")
        || full_name == "refs/stash"
}

/// The commits other worktrees are on without a branch: no ref leads to them, yet somebody, often an
/// agent, works there. Read from the files, as opening each worktree takes far longer.
pub(crate) fn detached_heads(r: &gix::Repository) -> Vec<ObjectId> {
    let common = r.common_dir();
    let linked = std::fs::read_dir(common.join("worktrees")).into_iter().flatten().flatten().map(|d| d.path());
    let mut heads: Vec<ObjectId> = std::iter::once(common.to_path_buf())
        .chain(linked)
        .filter_map(|dir| ObjectId::from_hex(std::fs::read(dir.join("HEAD")).ok()?.trim_ascii()).ok())
        .filter(|id| r.find_commit(*id).is_ok())
        .collect();
    heads.sort();
    heads.dedup();
    heads
}

/// Full name, short name and commit of every ref the history shows.
pub(crate) fn ref_commits(r: &gix::Repository) -> Result<Vec<(String, String, ObjectId)>, CoreError> {
    let mut commits = Vec::new();
    for mut reference in r.references().map_err(CoreError::git)?.all().map_err(CoreError::git)?.flatten() {
        let full = reference.name().as_bstr().to_string();
        if hidden(&full) {
            continue;
        }
        let short = reference.name().shorten().to_string();
        if let Ok(commit) = reference.peel_to_commit() {
            commits.push((full, short, commit.id));
        }
    }
    Ok(commits)
}

pub(crate) fn names_of(commits: Vec<(String, String, ObjectId)>) -> HashMap<ObjectId, Vec<String>> {
    let mut names: HashMap<ObjectId, Vec<String>> = HashMap::new();
    for (_, short, id) in commits {
        names.entry(id).or_default().push(short);
    }
    names
}

pub(crate) fn tips_of(r: &gix::Repository, commits: &[(String, String, ObjectId)], head: Option<ObjectId>, scope: &LogScope) -> Vec<ObjectId> {
    if let LogScope::Ref { name } = scope {
        let named = commits.iter().find(|(full, ..)| full == name).map(|(.., id)| *id);
        let detached = || ObjectId::from_hex(name.as_bytes()).ok().filter(|id| detached_heads(r).contains(id));
        return named.or_else(detached).into_iter().collect();
    }
    let others = if *scope == LogScope::Current { Vec::new() } else { detached_heads(r) };
    let mut named: Vec<(&str, ObjectId)> = commits
        .iter()
        .filter(|(full, ..)| match scope {
            LogScope::All => true,
            LogScope::Local => !full.starts_with("refs/remotes/"),
            LogScope::Current | LogScope::Ref { .. } => false,
        })
        .map(|(full, _, id)| (full.as_str(), *id))
        .collect();
    named.sort();
    let mut seen = std::collections::HashSet::new();
    head.into_iter().chain(named.into_iter().map(|(_, id)| id)).chain(others).filter(|id| seen.insert(*id)).collect()
}

/// Short names of the branches, remotes and tags pointing at each commit.
pub(crate) fn ref_names(r: &gix::Repository) -> Result<HashMap<ObjectId, Vec<String>>, CoreError> {
    Ok(names_of(ref_commits(r)?))
}

/// Where a history walk starts: HEAD first, then the refs `scope` includes sorted by full name.
/// The fixed order keeps the walk, and thus paging, stable.
pub(crate) fn tips(r: &gix::Repository, scope: &LogScope) -> Result<Vec<ObjectId>, CoreError> {
    Ok(tips_of(r, &ref_commits(r)?, r.head_id().ok().map(|id| id.detach()), scope))
}
