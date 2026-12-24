//! Worktrees: one checkout per agent task, so parallel agents never touch the same files.

use std::{
    collections::HashSet,
    fs,
    path::{Path, PathBuf},
    sync::Arc,
    time::UNIX_EPOCH,
};

use crate::{
    CoreError, RepoHandle,
    ai::AgentKind,
    ai_commit,
    checkpoint::{branch as head_ref, snapshot, write_tree},
    conflicts::operation,
    diff::FileDiff,
    history::{FileChange, changes_between, file_diff_between},
    ops::{git, git_write},
    process::StopSignal,
    pull_request::head,
    rewrite::index_tree,
    write::argv,
};

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WorktreeRow {
    pub path: String,
    /// Short branch name; None when detached.
    pub branch: Option<String>,
    pub head: String,
    /// The repository's main working tree.
    pub is_main: bool,
    /// The worktree this handle was opened on.
    pub is_current: bool,
    pub locked: bool,
    /// Its directory is gone; `git worktree prune` would remove the entry.
    pub prunable: bool,
}

/// What is in a linked worktree, for deciding what becomes of it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WorktreeState {
    pub path: String,
    /// Its commit and its files (tracked and untracked) as they were read. `bring_in_worktree` compares
    /// them, so that nothing the user hasn't seen is committed or thrown away.
    pub head: String,
    pub tree: String,
    /// Not committed, new files included.
    pub files: Vec<FileChange>,
    /// Committed on its branch, since that left the base.
    pub committed: Vec<FileChange>,
    pub merge_base: String,
    /// Commits the base doesn't have; the base is what the main worktree has checked out.
    pub ahead: u32,
    pub base: String,
    /// Commits that no branch, remote or tag holds: they go with the worktree.
    pub loose: u32,
    /// What git ignores in it (`.env`, build output); a folder that is ignored whole ends in "/". Goes with the folder.
    pub ignored: Vec<String>,
    /// Why it is locked, maybe empty; None when it isn't.
    pub lock: Option<String>,
    /// A merge, rebase or the like is under way in it.
    pub busy: bool,
    /// When it last changed: its last commit, or a changed file. Seconds since the Unix epoch.
    pub changed: i64,
}

/// What to do with a worktree the user looked at.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WorktreePlan {
    /// As it was shown.
    pub seen: WorktreeState,
    /// A new branch for its work, which then starts at its commit; None keeps the one it has.
    pub branch: Option<String>,
    /// Which of `seen.files` to commit, by path.
    pub paths: Vec<String>,
    pub message: String,
    /// Remove the worktree afterwards.
    pub close: bool,
    /// Also when changes or commits go with it. They are kept in a checkpoint, for undo.
    pub discard: bool,
    /// Also when it is locked.
    pub unlock: bool,
}

/// Git's own folder of the worktree at `dir`: its HEAD and index are there.
fn git_dir(dir: &Path) -> Result<PathBuf, CoreError> {
    Ok(PathBuf::from(git(dir, &["rev-parse", "--absolute-git-dir"], &[])?.trim_end_matches('\n')))
}

fn count(dir: &Path, args: &[&str]) -> Result<u32, CoreError> {
    Ok(git(dir, &[&["rev-list", "--count"], args].concat(), &[])?.trim().parse().unwrap_or(0))
}

/// Commits of the detached worktree at `dir` that nothing else holds.
fn loose(dir: &Path) -> Result<u32, CoreError> {
    if head_ref(dir)?.is_empty() { count(dir, &["HEAD", "--not", "--branches", "--remotes", "--tags"]) } else { Ok(0) }
}

/// The state of the worktree `row`; `base` is a commit and the name to show for it.
fn state(row: &WorktreeRow, base: (&str, &str)) -> Result<WorktreeState, CoreError> {
    let dir = Path::new(&row.path);
    let own = git_dir(dir)?;
    let (head, tree) = (head(dir)?, write_tree(dir, &own)?);
    let files = changes_between(dir, &head, &tree)?;
    // Unrelated histories have none; all of the branch is then its own.
    let merge_base = git(dir, &["merge-base", base.0, &head], &[1])?.trim().to_string();
    let committed = if merge_base.is_empty() { vec![] } else { changes_between(dir, &merge_base, &head)? };
    let ignored = git(dir, &["ls-files", "-z", "--others", "--ignored", "--exclude-standard", "--directory", "--no-empty-directory"], &[])?;
    let time = git(dir, &["show", "-s", "--format=%ct", "HEAD"], &[])?.trim().parse().unwrap_or(0);
    let modified = |f: &FileChange| {
        let at = fs::symlink_metadata(dir.join(&f.path)).ok()?.modified().ok()?;
        Some(at.duration_since(UNIX_EPOCH).ok()?.as_secs() as i64)
    };
    Ok(WorktreeState {
        path: row.path.clone(),
        ahead: count(dir, &[&head, &format!("^{}", base.0)])?,
        base: base.1.to_string(),
        loose: loose(dir)?,
        ignored: ignored.split_terminator('\0').map(String::from).collect(),
        lock: row.locked.then(|| fs::read_to_string(own.join("locked")).unwrap_or_default().trim().to_string()),
        busy: operation(&own).is_some(),
        changed: files.iter().filter_map(modified).max().unwrap_or(0).max(time),
        head,
        tree,
        files,
        committed,
        merge_base,
    })
}

/// Runs git in the worktree at `path`, from wherever undo runs. Beginning with "-C", it doesn't depend on
/// what the window has checked out (see `needs_head`): each command here checks that itself.
fn there(path: &str, args: &[&str]) -> Vec<String> {
    argv(&[&["-C", path], args].concat())
}

/// Commits, names and closes one worktree. Returns its undo.
fn carry_out(dir: &Path, row: &WorktreeRow, plan: &WorktreePlan) -> Result<Vec<Vec<String>>, CoreError> {
    let (path, seen) = (row.path.as_str(), &plan.seen);
    let at = Path::new(path);
    let name = at.file_name().unwrap_or_default().to_string_lossy();
    let own = git_dir(at)?;
    if operation(&own).is_some() {
        return Err(CoreError::coded("worktree_busy", &[&name], format!("A merge or rebase is under way in {name}. Finish or abort it there first.")));
    }
    if plan.close && row.locked && !plan.unlock {
        return Err(CoreError::coded("worktree_locked", &[&name], format!("{name} is locked")));
    }
    if head(at)? != seen.head || write_tree(at, &own)? != seen.tree {
        return Err(CoreError::coded("worktree_changed", &[&name], format!("{name} changed since it was shown. Look at it again.")));
    }
    let chosen: HashSet<&str> = plan.paths.iter().map(String::as_str).collect();
    let (commit, left): (Vec<&FileChange>, Vec<&FileChange>) = seen.files.iter().partition(|f| chosen.contains(f.path.as_str()));
    let named = plan.branch.as_deref().map(str::trim).filter(|b| !b.is_empty());
    let nameless = row.branch.is_none() && named.is_none();
    if nameless && !commit.is_empty() {
        return Err(CoreError::coded("worktree_nameless", &[&name], format!("{name} is on no branch. Give its work a branch name.")));
    }
    if plan.close && !plan.discard && (!left.is_empty() || (nameless && loose(at)? > 0)) {
        return Err(CoreError::coded("worktree_dirty", &[&name], format!("{name} has work that would be lost")));
    }

    // Until it is closed, a failure puts everything back.
    let index = index_tree(at)?;
    let start: Vec<&str> = row.branch.as_deref().map_or_else(|| vec!["switch", "-q", "--detach", &seen.head], |b| vec!["switch", "-q", b]);
    if let Some(new) = named {
        git_write(at, &["switch", "-q", "--no-track", "-c", new], None)?;
    }
    let undo_branch = |undo: &mut Vec<Vec<String>>| {
        if let Some(new) = named {
            undo.push(there(path, &start));
            undo.push(there(path, &["branch", "-q", "-D", new]));
        }
    };
    let made = if commit.is_empty() {
        Ok(())
    } else {
        // From HEAD's files on: what else is staged stays out, and a file renamed with git goes as a whole.
        let paths: String = commit.iter().flat_map(|f| f.old_path.iter().chain([&f.path])).map(|p| format!("{p}\0")).collect();
        git_write(at, &["reset", "-q"], None)
            .and_then(|_| git_write(at, &["add", "-A", "--pathspec-from-file=-", "--pathspec-file-nul"], Some(&paths)))
            .and_then(|_| git_write(at, &["commit", "-q", "-F", "-"], Some(plan.message.trim())))
            .map(drop)
    };
    if let Err(e) = made {
        let mut back = vec![];
        undo_branch(&mut back);
        back.push(there(path, &["read-tree", &index]));
        for cmd in back {
            git_write(dir, &cmd.iter().map(String::as_str).collect::<Vec<_>>(), None)?;
        }
        return Err(e);
    }
    let now = head(at)?;
    let on = named.map(String::from).or(row.branch.clone());

    let mut undo = vec![];
    if let Some(on) = &on {
        // Does nothing, unless the branch has moved or is gone: then nothing after it runs either.
        undo.push(there(".", &["update-ref", &format!("refs/heads/{on}"), &now, &now]));
    }
    let mut closed = Ok(());
    if plan.close {
        // Hooks may have written files, so not `left`: whatever is there.
        let dirty = !git(at, &["status", "--porcelain"], &[])?.is_empty();
        if dirty && !plan.discard && left.is_empty() {
            closed = Err(CoreError::coded("worktree_dirty", &[&name], format!("{name} has work that would be lost")));
        }
        let kept = if plan.discard && dirty { Some(snapshot(at, &own, "Before closing a worktree")?) } else { None };
        // A commit no branch holds stays reachable for undo as a checkpoint's parent.
        if nameless && plan.discard && kept.is_none() {
            snapshot(at, &own, "Before closing a worktree")?;
        }
        let relock = there(".", &["worktree", "lock", "--reason", seen.lock.as_deref().unwrap_or_default(), path]);
        if row.locked {
            closed = closed.and_then(|_| git_write(dir, &["worktree", "unlock", path], None).map(drop));
        }
        let mut args = vec!["worktree", "remove"];
        if kept.is_some() {
            args.push("--force");
        }
        args.push(path);
        closed = closed.and_then(|_| git_write(dir, &args, None).map(drop));
        if closed.is_ok() {
            undo.push(there(".", &match &on {
                Some(b) => vec!["worktree", "add", "-q", path, b],
                None => vec!["worktree", "add", "-q", "--detach", path, &now],
            }));
            if let Some(cp) = &kept {
                undo.push(there(path, &["restore", &format!("--source={cp}"), "--worktree", "--", "."]));
            }
            if row.locked {
                undo.push(relock);
            }
        } else if row.locked {
            let _ = git_write(dir, &relock.iter().map(String::as_str).collect::<Vec<_>>(), None);
        }
    }
    if !commit.is_empty() {
        // The commit's files go back to being changes; again only if nothing was committed since.
        undo.push(there(path, &["update-ref", "HEAD", &seen.head, &now]));
    }
    undo_branch(&mut undo);
    if !commit.is_empty() || plan.close {
        undo.push(there(path, &["read-tree", &index]));
    }
    match closed {
        Ok(()) => Ok(undo),
        // Nothing was done before it: nothing to take back either.
        Err(e) if commit.is_empty() && named.is_none() => Err(e),
        Err(e) => {
            for cmd in undo.iter().skip(on.is_some() as usize) {
                git_write(dir, &cmd.iter().map(String::as_str).collect::<Vec<_>>(), None)?;
            }
            Err(e)
        }
    }
}

fn parse(porcelain: &str, current: &Path) -> Vec<WorktreeRow> {
    let canon = |p: &Path| p.canonicalize().unwrap_or_else(|_| p.to_path_buf());
    let current = canon(current);
    porcelain
        .split("\n\n")
        .filter(|b| !b.trim().is_empty())
        .enumerate()
        .filter_map(|(i, block)| {
            let mut row = WorktreeRow { path: String::new(), branch: None, head: String::new(), is_main: i == 0, is_current: false, locked: false, prunable: false };
            for line in block.lines() {
                let (key, value) = line.split_once(' ').unwrap_or((line, ""));
                match key {
                    "worktree" => row.path = value.to_string(),
                    "HEAD" => row.head = value.to_string(),
                    "branch" => row.branch = Some(value.trim_start_matches("refs/heads/").to_string()),
                    "locked" => row.locked = true,
                    "prunable" => row.prunable = true,
                    _ => {}
                }
            }
            if row.path.is_empty() {
                return None;
            }
            row.is_current = canon(Path::new(&row.path)) == current;
            Some(row)
        })
        .collect()
}

#[uniffi::export]
impl RepoHandle {
    /// Main worktree first, then linked ones in git's order.
    pub fn worktrees(&self) -> Result<Vec<WorktreeRow>, CoreError> {
        let dir = self.workdir_path()?;
        Ok(parse(&git(&dir, &["worktree", "list", "--porcelain"], &[])?, &dir))
    }

    /// Where a new worktree for `name` goes by default: next to the main worktree,
    /// in `<repo>.worktrees/<name>` (slashes in branch names become dashes).
    pub fn default_worktree_path(&self, name: String) -> Result<String, CoreError> {
        let main = self.worktrees()?.into_iter().next().map(|w| PathBuf::from(w.path)).unwrap_or(self.workdir_path()?);
        let repo = main.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| "repo".into());
        let parent = main.parent().map(Path::to_path_buf).unwrap_or_else(|| main.clone());
        Ok(parent.join(format!("{repo}.worktrees")).join(name.replace('/', "-")).display().to_string())
    }

    /// Adds a worktree at `path` on `branch`: a new branch from `start` (default HEAD) when
    /// `create`, otherwise an existing one. Undo removes it again, refusing if it has changes.
    pub fn add_worktree(&self, path: String, branch: String, create: bool, start: Option<String>) -> Result<(), CoreError> {
        self.mutate(&format!("Add Worktree {branch}"), |dir| {
            let mut args = vec!["worktree", "add"];
            if create {
                args.extend(["-b", &branch, &path]);
                if let Some(s) = &start {
                    args.push(s);
                }
            } else {
                args.extend([path.as_str(), branch.as_str()]);
            }
            // git creates the branch before it checks the folder, so a refused add would leave
            // it behind and make the retry fail with "branch already exists".
            let is_new = create && git(dir, &["rev-parse", "-q", "--verify", &format!("refs/heads/{branch}")], &[1])?.trim().is_empty();
            if let Err(e) = git_write(dir, &args, None) {
                if is_new {
                    let _ = git_write(dir, &["branch", "-D", &branch], None);
                }
                return Err(e);
            }
            let mut undo = vec![argv(&["worktree", "remove", &path])];
            if create {
                undo.push(argv(&["branch", "-D", &branch]));
            }
            Ok(undo)
        })
    }

    /// Removes the worktree at `path` (its branch stays). Without `force`, git refuses when it has
    /// uncommitted changes. Undo checks the same branch (or commit) out there again.
    pub fn remove_worktree(&self, path: String, force: bool) -> Result<(), CoreError> {
        let row = self.linked(&path)?;
        if row.is_current {
            return Err(protected());
        }
        self.mutate(&format!("Remove Worktree {}", row.branch.as_deref().unwrap_or(&path)), |dir| {
            let mut args = vec!["worktree", "remove"];
            if force {
                args.push("--force");
            }
            args.push(&path);
            git_write(dir, &args, None)?;
            Ok(vec![match &row.branch {
                Some(b) => argv(&["worktree", "add", &path, b]),
                None => argv(&["worktree", "add", "--detach", &path, &row.head]),
            }])
        })
    }

    /// What is in each linked worktree, in the order of `worktrees`; without those whose folder is gone or
    /// can't be read. Changes nothing in them.
    // ponytail: leaves the changed files' content as loose objects, as a checkpoint does, until git gc.
    pub fn worktree_states(&self) -> Result<Vec<WorktreeState>, CoreError> {
        let rows = self.worktrees()?;
        let Some(main) = rows.first() else { return Ok(vec![]) };
        let base = (main.head.as_str(), main.branch.as_deref().unwrap_or(&main.head[..main.head.len().min(8)]));
        let linked: Vec<&WorktreeRow> = rows.iter().filter(|w| !w.is_main && !w.prunable).collect();
        let mut states = vec![];
        for some in linked.chunks(4) { // each runs git a dozen times
            std::thread::scope(|s| {
                let running: Vec<_> = some.iter().map(|w| s.spawn(move || state(w, base))).collect();
                states.extend(running.into_iter().filter_map(|t| t.join().ok()?.ok()));
            });
        }
        Ok(states)
    }

    /// Diff of one of `seen`'s files: a committed one, or one that isn't yet.
    pub fn worktree_file_diff(&self, seen: WorktreeState, file: FileChange, committed: bool) -> Result<FileDiff, CoreError> {
        let (from, to) = if committed { (&seen.merge_base, &seen.head) } else { (&seen.head, &seen.tree) };
        file_diff_between(&self.workdir_path()?, from, to, &file)
    }

    /// Commits what the user chose of a worktree on its branch or a new one, which the main worktree then
    /// has too, and closes the worktree if asked. Fails, with everything as it was, when the worktree
    /// changed since it was shown (`worktree_changed`) or work would be lost (`worktree_dirty`). Undoable.
    pub fn bring_in_worktree(&self, plan: WorktreePlan) -> Result<(), CoreError> {
        let path = &plan.seen.path;
        let row = self.linked(path)?;
        if plan.close && row.is_current {
            return Err(protected());
        }
        let op = match (plan.paths.is_empty() && plan.branch.is_none(), plan.close) {
            (true, _) => "Close Worktree",
            (false, true) => "Bring In and Close Worktree",
            (false, false) => "Bring In Worktree",
        };
        self.mutate(op, |dir| carry_out(dir, &row, &plan))
    }

    /// A message for the commit of `paths`, written by `agent` until `stop`. Doesn't change anything.
    pub fn suggest_worktree_message(&self, seen: WorktreeState, paths: Vec<String>, agent: AgentKind, stop: Arc<StopSignal>) -> Result<String, CoreError> {
        let files = seen.files.iter().filter(|f| paths.contains(&f.path)).flat_map(|f| f.old_path.iter().chain([&f.path]));
        let files: Vec<&str> = files.map(String::as_str).collect();
        ai_commit::suggest(Path::new(&seen.path), &[&seen.head, &seen.tree], &files, &agent, &stop)
    }
}

fn protected() -> CoreError {
    CoreError::coded("worktree_protected", &[], "The main worktree and the one open in this window can't be removed")
}

impl RepoHandle {
    fn linked(&self, path: &str) -> Result<WorktreeRow, CoreError> {
        let row = self.worktrees()?.into_iter().find(|w| w.path == path);
        let row = row.ok_or_else(|| CoreError::Git { msg: format!("{path} is not a worktree of this repository") })?;
        if row.is_main { Err(protected()) } else { Ok(row) }
    }

    /// The error for a branch that can't be checked out here because another worktree has it.
    pub(crate) fn in_worktree(&self, branch: &str) -> Option<CoreError> {
        let holder = self.worktrees().ok()?.into_iter().find(|w| !w.is_current && w.branch.as_deref() == Some(branch))?;
        let msg = format!("{branch} is checked out in another worktree: {}", holder.path);
        Some(CoreError::coded("branch_in_worktree", &[branch, &holder.path], msg))
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn parses_porcelain() {
        let out = "worktree /r\nHEAD aaa\nbranch refs/heads/main\n\nworktree /r.wt/x\nHEAD bbb\ndetached\nlocked reason\n\nworktree /gone\nHEAD ccc\nbranch refs/heads/feature/y\nprunable gitdir file points to non-existent location\n";
        let rows = super::parse(out, std::path::Path::new("/r.wt/x"));
        assert_eq!(rows.len(), 3);
        assert!(rows[0].is_main && rows[0].branch.as_deref() == Some("main"));
        assert!(rows[1].is_current && rows[1].branch.is_none() && rows[1].locked && rows[1].head == "bbb");
        assert!(rows[2].prunable && rows[2].branch.as_deref() == Some("feature/y"));
    }
}
