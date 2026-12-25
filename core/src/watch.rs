//! Live refresh: file system events (FSEvents / inotify / ReadDirectoryChangesW via notify),
//! debounced and classified so the UI refreshes only what changed.

use std::{
    path::{Path, PathBuf},
    time::Duration,
};

use notify_debouncer_mini::{
    DebounceEventResult, DebouncedEventBatch, Debouncer, new_debouncer,
    notify::{RecommendedWatcher, RecursiveMode},
};

use crate::CoreError;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ChangeEvent {
    /// Files in the working tree or the index changed: refresh status and the open diff.
    Worktree,
    /// HEAD, refs or anything else in .git changed: refresh everything (branch, history, status).
    Refs,
}

#[uniffi::export(with_foreign)]
pub trait RepoObserver: Send + Sync {
    fn on_change(&self, event: ChangeEvent);
}

pub type Watcher = Debouncer<RecommendedWatcher>;

pub fn start(repo: gix::ThreadSafeRepository, observer: std::sync::Arc<dyn RepoObserver>) -> Result<Watcher, CoreError> {
    let r = repo.to_thread_local();
    let workdir = r.workdir().map(Path::to_path_buf);
    let git_dir = r.git_dir().to_path_buf();
    // For a linked worktree gix gives <git_dir>/../.., which would pass for a folder inside git_dir below.
    let common_dir = canonical(r.common_dir());

    let mut debouncer = new_debouncer(Duration::from_millis(100), move |res: DebounceEventResult| {
        let event = match res {
            Ok(DebouncedEventBatch::Events(events)) => {
                let paths: Vec<PathBuf> = events.into_iter().map(|e| e.path).collect();
                classify(&repo.to_thread_local(), &paths)
            }
            Ok(_) => Some(ChangeEvent::Refs), // Rescan: events were missed, refresh everything
            Err(_) => None,
        };
        if let Some(event) = event {
            observer.on_change(event);
        }
    })
    .map_err(|e| CoreError::Git { msg: format!("file watcher: {e}") })?;

    let mut roots: Vec<PathBuf> = workdir.into_iter().collect();
    for dir in [git_dir, common_dir] {
        if !roots.iter().any(|r| dir.starts_with(r)) {
            roots.push(dir);
        }
    }
    for root in roots {
        debouncer
            .watcher()
            .watch(&root, RecursiveMode::Recursive)
            .map_err(|e| CoreError::Git { msg: format!("watch {}: {e}", root.display()) })?;
    }
    Ok(debouncer)
}

/// Refs wins over Worktree; `None` when every path is noise (objects, lock files, ignored files).
pub(crate) fn classify(repo: &gix::Repository, paths: &[PathBuf]) -> Option<ChangeEvent> {
    // Canonicalize roots: events may name /var/... where the repository is /private/var/... on macOS.
    let git_dirs = [canonical(repo.git_dir()), canonical(repo.common_dir())];
    let workdir = repo.workdir().map(canonical);
    let mut excludes = None;
    let mut worktree = false;

    for path in paths {
        let path = canonical(path);
        if let Some(rel) = git_dirs.iter().find_map(|g| path.strip_prefix(g).ok()) {
            if rel == Path::new("index") {
                worktree = true;
                continue;
            }
            // otto/ holds our own oplog and checkpoint index; the operations themselves emit real events.
            // What another worktree has staged shows in its own window only.
            let other = rel.strip_prefix("worktrees").ok().map(|r| r.components().skip(1).collect::<PathBuf>());
            let noise = ["objects", "logs", "otto"].iter().any(|d| other.as_deref().unwrap_or(rel).starts_with(d))
                || rel.extension().is_some_and(|e| e == "lock")
                || other.is_some_and(|r| r == Path::new("index"));
            // The list of stashes is a log: dropping an older one changes nothing else.
            if !noise || rel == Path::new("logs/refs/stash") {
                return Some(ChangeEvent::Refs);
            }
            continue;
        }
        let Some(rel) = workdir.as_ref().and_then(|w| path.strip_prefix(w).ok()) else { continue };
        if worktree || rel.as_os_str().is_empty() {
            continue;
        }
        let stack = excludes.get_or_insert_with(|| {
            let index = repo.index_or_empty().ok()?;
            repo.excludes(&index, None, Default::default()).ok()
        });
        worktree = !is_ignored(stack.as_mut(), rel);
    }
    worktree.then_some(ChangeEvent::Worktree)
}

/// Resolves symlinks like `canonicalize`, also for a path that is gone (a deleted file):
/// its nearest existing parent is resolved instead, or the event would never match the repository.
fn canonical(p: &Path) -> PathBuf {
    p.canonicalize().unwrap_or_else(|_| match (p.parent(), p.file_name()) {
        (Some(parent), Some(name)) => canonical(parent).join(name),
        _ => p.to_path_buf(),
    })
}

/// A path is ignored if it or any parent directory matches an exclude pattern (e.g. `/target`).
fn is_ignored(stack: Option<&mut gix::AttributeStack<'_>>, rel: &Path) -> bool {
    let Some(stack) = stack else { return false };
    let mut prefix = PathBuf::new();
    let mut parts = rel.components().peekable();
    while let Some(part) = parts.next() {
        prefix.push(part);
        let mode = parts.peek().is_some().then_some(gix::index::entry::Mode::DIR);
        if stack.at_path(&prefix, mode).is_ok_and(|p| p.is_excluded()) {
            return true;
        }
    }
    false
}
