//! What the steps of a plan (plain_words.rs) make of the history, before any of them runs: the history's own
//! rows, with the commits that come and those that go. Worked out from names and parents alone, so a merge or
//! a rebase is shown as if it has no conflicts, and where some are likely that is said.

use std::{
    collections::{BTreeMap, HashMap, HashSet},
    path::Path,
    sync::Arc,
};

use gix::ObjectId;

use crate::{
    CoreError, RepoHandle,
    ai::AgentKind,
    ai_commit::suggest,
    checkpoint::write_tree,
    ops::{git, git_write},
    order::History,
    plain_words::{GitAction, GitPlan, commit_id, full_name},
    process::StopSignal,
    repo::{LogRow, LogScope, detached_heads, names_of, ref_commits, shallow, tips_of},
    rewrite::{EMPTY_TREE, ResetMode, oldest_first},
    text::Text,
};

/// Commits written again by one step that are shown one by one.
const COPIED: &str = "--max-count=100";

/// The top of the history as the plan leaves it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct GitPreview {
    /// Commits that come have a made-up id, no author and no time. Branches are where they will be.
    pub rows: Vec<LogRow>,
    /// Ids of the rows that the steps make.
    pub coming: Vec<String>,
    /// Ids of the rows that no branch, remote branch or tag leads to afterwards.
    pub leaving: Vec<String>,
    /// Checked out at the end; empty when none is.
    pub branch: String,
    /// Files with uncommitted changes at the end; None when that can't be told before.
    pub changes: Option<u32>,
    /// Found by merging without touching anything. A rebase is judged by a merge of the same two sides. Only for
    /// steps whose commits are there already, so none here doesn't promise none.
    pub conflicts: Vec<ExpectedConflict>,
}

/// A step that will probably stop on conflicts.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ExpectedConflict {
    pub step: u32,
    pub files: Vec<String>,
}

struct Coming {
    id: String,
    parents: Vec<String>,
    summary: String,
}

/// Branches and commits as the steps so far leave them. A commit is named by its id, also one that isn't made yet.
struct After<'a> {
    dir: &'a Path,
    /// Length of an id.
    width: usize,
    branches: BTreeMap<String, String>,
    branch: Option<String>,
    head: Option<String>,
    coming: Vec<Coming>,
    changes: Option<u32>,
    staged: u32,
    /// HEAD as it is now, and the files that aren't as they are in it, while no step has changed either.
    now: Option<(String, HashSet<String>)>,
    conflicts: Vec<ExpectedConflict>,
}

impl After<'_> {
    fn add(&mut self, parents: Vec<String>, summary: &str) {
        let id = format!("{:0>1$x}", self.coming.len() + 1, self.width);
        self.coming.push(Coming { id: id.clone(), parents, summary: summary.lines().next().unwrap_or("").trim().into() });
        self.go(Some(id));
    }

    /// HEAD and its branch are at `id` now.
    fn go(&mut self, id: Option<String>) {
        if let (Some(b), Some(id)) = (&self.branch, &id) {
            self.branches.insert(b.clone(), id.clone());
        }
        self.head = id;
    }

    /// The commits that come in the history of `from`, and the ones there are that it goes on with.
    fn split(&self, from: &str) -> (HashSet<&str>, Vec<String>) {
        let (mut coming, mut real, mut left) = (HashSet::new(), Vec::new(), vec![from]);
        while let Some(id) = left.pop() {
            match self.coming.iter().find(|c| c.id == id) {
                Some(c) => {
                    if coming.insert(c.id.as_str()) {
                        left.extend(c.parents.iter().map(String::as_str));
                    }
                }
                None if !real.iter().any(|r| r == id) => real.push(id.to_string()),
                None => (),
            }
        }
        (coming, real)
    }

    /// Whether `id` is in the history of `of`.
    fn has(&self, of: &str, id: &str) -> bool {
        let (coming, real) = self.split(of);
        coming.contains(id) || !self.coming.iter().any(|c| c.id == id) && real.iter().any(|r| git(self.dir, &["merge-base", "--is-ancestor", id, r], &[]).is_ok())
    }

    /// Subjects of what is in `from`'s history and not in `without`'s, oldest first and without merges.
    fn between(&self, from: &str, without: &str) -> Vec<String> {
        let ((coming, real), (not_coming, not_real)) = (self.split(from), self.split(without));
        let args = [&["log", "--no-show-signature", "--format=%s", "--topo-order", "--no-merges", COPIED][..], &real.iter().map(String::as_str).collect::<Vec<_>>(), &["--not"], &not_real.iter().map(String::as_str).collect::<Vec<_>>()].concat();
        let mut list: Vec<String> = git(self.dir, &args, &[]).unwrap_or_default().lines().rev().map(String::from).collect();
        let new = |c: &&Coming| coming.contains(c.id.as_str()) && !not_coming.contains(c.id.as_str()) && c.parents.len() < 2;
        list.extend(self.coming.iter().filter(new).map(|c| c.summary.clone()));
        list
    }

    fn subject(&self, id: &str) -> String {
        match self.coming.iter().find(|c| c.id == id) {
            Some(c) => c.summary.clone(),
            None => git(self.dir, &["log", "-1", "--no-show-signature", "--format=%s", id], &[]).unwrap_or_default().trim().into(),
        }
    }

    fn parents(&self, id: &str) -> Vec<String> {
        match self.coming.iter().find(|c| c.id == id) {
            Some(c) => c.parents.clone(),
            None => git(self.dir, &["log", "-1", "--no-show-signature", "--format=%P", id], &[]).unwrap_or_default().split_whitespace().map(String::from).collect(),
        }
    }

    /// Notes that step `n` will conflict when `theirs` comes into `ours`, as the change since `base` or, without, as a merge.
    fn try_out(&mut self, n: usize, base: Option<&str>, ours: &str, theirs: &str) {
        if [Some(ours), Some(theirs), base].into_iter().flatten().any(|id| self.coming.iter().any(|c| c.id == id)) {
            return;
        }
        let base = base.map(|b| format!("--merge-base={b}"));
        let args: Vec<&str> = ["merge-tree", "--write-tree", "--no-messages", "--name-only", "-z"].into_iter().chain(base.as_deref()).chain([ours, theirs]).collect();
        // Older gits can't do this, and then nothing is said.
        let merged = git(self.dir, &args, &[1]).unwrap_or_default();
        let mut files: Vec<String> = merged.split('\0').skip(1).map(|f| f.trim().to_string()).filter(|f| !f.is_empty()).collect();
        files.dedup();
        if !files.is_empty() {
            self.conflicts.push(ExpectedConflict { step: n as u32, files });
        }
    }

    /// Files that will have changes after a reset to `id` that leaves the working tree alone.
    fn left_by(&self, id: &str) -> Option<u32> {
        let (head, changed) = self.now.as_ref()?;
        let moved = git(self.dir, &["diff", "--name-only", "--no-renames", "-z", id, head], &[]).ok()?;
        // One that is changed again could be as it was in `id`. Rare, and then it is one too many.
        Some(moved.split_terminator('\0').map(String::from).chain(changed.iter().cloned()).collect::<HashSet<_>>().len() as u32)
    }

    fn target(&self, name: &str) -> Option<String> {
        self.branches.get(name).cloned().or_else(|| commit_id(self.dir, &full_name(self.dir, name).unwrap_or_else(|| name.into())))
    }

    fn setting(&self, name: &str) -> String {
        git(self.dir, &["config", name], &[1]).unwrap_or_default().trim().into()
    }

    /// As git words it. It also knows whether to name the branch merged into.
    fn merge_message(&self, name: &str, id: &str) -> String {
        let kind = if self.branches.contains_key(name) {
            "branch"
        } else {
            match full_name(self.dir, name) {
                Some(f) if f.starts_with("refs/remotes/") => "remote-tracking branch",
                Some(f) if f.starts_with("refs/tags/") => "tag",
                _ => "commit",
            }
        };
        let (_, real) = self.split(id);
        let merged = format!("{}\t\t{kind} '{name}' of .\n", real.first().map_or("", String::as_str));
        let asked = git_write(self.dir, &["fmt-merge-msg", "--into-name", self.branch.as_deref().unwrap_or("HEAD")], Some(&merged));
        asked.ok().filter(|m| !m.trim().is_empty()).unwrap_or_else(|| format!("Merge {kind} '{name}'"))
    }

    fn step(&mut self, n: usize, action: &GitAction) {
        let head = self.head.clone();
        match action {
            GitAction::Checkout { branch, remote } => {
                let local = if *remote { branch.split_once('/').map_or(branch.as_str(), |(_, b)| b) } else { branch };
                let id = self.branches.get(local).cloned().or_else(|| self.target(branch));
                self.branch = Some(local.into());
                self.go(id);
            }
            GitAction::CreateBranch { name, start, checkout } => {
                let id = match start { Some(s) => self.target(s), None => head };
                if let Some(id) = &id {
                    self.branches.insert(name.clone(), id.clone());
                }
                if *checkout {
                    self.branch = Some(name.clone());
                    self.go(id);
                }
            }
            GitAction::RenameBranch { name, new_name } => {
                if let Some(id) = self.branches.remove(name) {
                    self.branches.insert(new_name.clone(), id);
                }
                if self.branch.as_ref() == Some(name) {
                    self.branch = Some(new_name.clone());
                }
            }
            GitAction::DeleteBranch { name } => {
                self.branches.remove(name);
            }
            GitAction::Merge { branch } => {
                let (Some(head), Some(other)) = (head, self.target(branch)) else { return };
                if self.has(&head, &other) {
                    return; // up to date
                }
                if self.has(&other, &head) && self.setting("merge.ff") != "false" {
                    self.go(Some(other));
                } else {
                    self.try_out(n, None, &head, &other);
                    let message = self.merge_message(branch, &other);
                    self.add(vec![head, other], &message);
                }
            }
            GitAction::Rebase { onto } => {
                let (Some(head), Some(onto)) = (head, self.target(onto)) else { return };
                if self.has(&head, &onto) {
                    return;
                }
                if !self.has(&onto, &head) {
                    self.try_out(n, None, &onto, &head);
                }
                let moved = self.between(&head, &onto);
                self.put(Some(onto), moved);
            }
            GitAction::CherryPick { ids } => {
                let ids = oldest_first(self.dir, ids).unwrap_or_default();
                if let (Some(head), Some(first)) = (&head, ids.first()) && let [parent] = &self.parents(first)[..] {
                    self.try_out(n, Some(parent), head, first);
                }
                let picked = ids.iter().map(|id| self.subject(id)).collect();
                self.put(head, picked);
            }
            GitAction::Revert { id } => {
                if let (Some(head), Some(parent)) = (&head, self.parents(id).first()) {
                    self.try_out(n, Some(id), head, parent);
                }
                let message = format!("Revert \"{}\"", self.subject(id));
                self.put(head, vec![message]);
            }
            GitAction::Reset { target, mode } => {
                let id = if target == "HEAD" { head.clone() } else { self.target(target) };
                self.changes = match mode {
                    ResetMode::Hard => Some(0),
                    ResetMode::Keep => self.changes,
                    _ if id == head => self.changes,
                    _ => id.as_ref().filter(|_| head == self.now.as_ref().map(|n| n.0.clone())).and_then(|id| self.left_by(id)),
                };
                self.now = None;
                self.go(id);
            }
            GitAction::Squash { ids, message } => {
                let (Some(head), Some(first), Some(last)) = (head, ids.first(), ids.last()) else { return };
                let later = self.between(&head, last);
                let base = self.parents(first);
                self.add(base, message);
                let joined = self.head.clone();
                self.put(joined, later);
            }
            GitAction::Commit { message, all } => {
                self.add(head.into_iter().collect(), message);
                self.committed(*all);
            }
            GitAction::Amend { message, all } => {
                let Some(head) = head else { return };
                let message = if message.trim().is_empty() { self.subject(&head) } else { message.clone() };
                let parents = self.parents(&head);
                self.add(parents, &message);
                self.committed(*all);
            }
            GitAction::Stash { .. } => self.changes = Some(0),
            GitAction::ApplyStash { .. } => self.changes = None,
            // What a pull brings is known once it has asked the remote.
            GitAction::DropStash { .. } | GitAction::Fetch | GitAction::Pull => (),
        }
    }

    /// New commits with these messages, one on the other, on top of `on`.
    fn put(&mut self, on: Option<String>, messages: Vec<String>) {
        self.go(on);
        for m in messages {
            let parents = self.head.clone().into_iter().collect();
            self.add(parents, &m);
        }
    }

    fn committed(&mut self, all: bool) {
        // A file can be staged in part, so what stays is only sure when nothing was staged or all of it goes.
        self.changes = if all { Some(0) } else { self.changes.filter(|_| self.staged == 0) };
        self.staged = 0;
    }
}

fn oid(id: &str) -> Option<ObjectId> {
    ObjectId::from_hex(id.as_bytes()).ok()
}

#[uniffi::export]
impl RepoHandle {
    /// The first `limit` rows of the history of `scope` as `plan` leaves it. Changes nothing.
    pub fn preview_git_plan(&self, plan: GitPlan, scope: LogScope, limit: u32) -> Result<GitPreview, CoreError> {
        let dir = self.workdir_path()?;
        let r = self.repo.to_thread_local();
        let head = r.head_id().ok().map(|id| id.detach());
        let refs = ref_commits(&r)?;
        let before: BTreeMap<String, String> = refs.iter().filter_map(|(full, _, id)| Some((full.strip_prefix("refs/heads/")?.to_string(), id.to_string()))).collect();
        let branch = git(&dir, &["symbolic-ref", "-q", "--short", "HEAD"], &[1])?.trim().to_string();
        let files = self.status()?;
        let changed: HashSet<&str> = files.iter().map(|f| f.path.as_str()).collect();
        let mut after = After {
            dir: &dir,
            width: r.object_hash().len_in_hex(),
            branches: before.clone(),
            branch: Some(branch).filter(|b| !b.is_empty()),
            head: head.map(|h| h.to_string()),
            coming: vec![],
            changes: Some(changed.len() as u32),
            staged: files.iter().filter(|f| f.staged).count() as u32,
            now: head.map(|h| (h.to_string(), changed.iter().map(|f| f.to_string()).collect())),
            conflicts: vec![],
        };
        for (n, step) in plan.steps.iter().enumerate() {
            after.step(n, &step.action);
            if matches!(step.action, GitAction::Commit { .. } | GitAction::Amend { .. } | GitAction::Stash { .. } | GitAction::ApplyStash { .. }) {
                after.now = None;
            }
        }

        // What moved is shown whatever the history's scope is: where it was, and where it goes.
        let moved_from = before.iter().filter(|(name, id)| after.branches.get(*name) != Some(*id)).map(|(_, id)| id.clone());
        let old: Vec<String> = moved_from.chain(head.map(|h| h.to_string())).collect();
        let moved_to = after.branches.iter().filter(|(name, id)| before.get(*name) != Some(*id)).map(|(_, id)| id).chain(&after.head);
        let new: Vec<String> = moved_to.flat_map(|id| after.split(id).1).collect();
        let mut tips = tips_of(&r, &refs, head, &scope);
        // All that the new commits stand on, also those no branch is at.
        let under = after.coming.iter().flat_map(|c| &c.parents).filter(|p| !after.coming.iter().any(|c| c.id == **p));
        tips.extend(old.iter().chain(&new).chain(under).filter_map(|id| oid(id)));
        let mut seen = HashSet::new();
        tips.retain(|t| seen.insert(*t));

        // A detached HEAD that is left leads to nothing; other worktrees' still do.
        let others = detached_heads(&r).into_iter().filter(|h| after.branch.is_none() && after.head == head.map(|h| h.to_string()) || Some(*h) != head).map(|h| h.to_string());
        let mut kept: Vec<String> = after.branches.values().chain(&after.head).flat_map(|id| after.split(id).1).chain(others).collect();
        kept.sort_unstable();
        kept.dedup();
        let most = format!("--max-count={limit}");
        let leaving = if old.is_empty() {
            String::new()
        } else {
            let args: Vec<&str> = ["rev-list", &most].into_iter().chain(old.iter().map(String::as_str)).chain(["--not", "--remotes", "--tags"]).chain(kept.iter().map(String::as_str)).collect();
            git(&dir, &args, &[])?
        };
        let leaving: HashSet<&str> = leaving.lines().collect();

        let mut history = History::new(&r, tips, shallow(&r), None)?;
        let made: Vec<(ObjectId, Vec<ObjectId>)> = after.coming.iter().filter_map(|c| Some((oid(&c.id)?, c.parents.iter().filter_map(|p| oid(p)).collect()))).collect();
        history.extend(&r, &made, after.head.as_deref().and_then(oid));
        let (all, toggled) = self.folds.lock().unwrap_or_else(|e| e.into_inner()).clone();
        history.fold(all, &toggled);

        // As the history has them: branches first, then remote branches and tags.
        let names = after.branches.iter().filter_map(|(name, id)| Some((String::new(), name.clone(), oid(id)?)));
        let mut names = names_of(names.chain(refs.into_iter().filter(|(full, ..)| !full.starts_with("refs/heads/"))).collect());
        let coming: HashMap<ObjectId, &Coming> = after.coming.iter().filter_map(|c| Some((oid(&c.id)?, c))).collect();
        let rows = history.rows(0, limit as usize).into_iter().map(|g| {
            let (summary, author, time) = match coming.get(&g.id) {
                Some(c) => (c.summary.clone(), String::new(), 0),
                None => {
                    let commit = r.find_commit(g.id).map_err(CoreError::git)?;
                    let text = Text::new(&commit.data);
                    let author = text.signature("author");
                    (text.summary(), text.decode(author.name).into_owned(), author.time)
                }
            };
            let id = g.id.to_string();
            let is_head = after.head.as_ref() == Some(&id);
            Ok(LogRow { id, summary, author, time, refs: names.remove(&g.id).unwrap_or_default(), is_head, col: g.col, top: g.top, bottom: g.bottom, fold: None })
        });
        let rows = rows.collect::<Result<Vec<_>, CoreError>>()?;
        let of = |wanted: &dyn Fn(&LogRow) -> bool| rows.iter().filter(|r| wanted(r)).map(|r| r.id.clone()).collect();
        Ok(GitPreview {
            coming: of(&|r| after.coming.iter().any(|c| c.id == r.id)),
            leaving: of(&|r| leaving.contains(r.id.as_str())),
            branch: after.branch.unwrap_or_default(),
            changes: after.changes,
            conflicts: after.conflicts,
            rows,
        })
    }

    /// The plan with another name for the branch that step `step` creates or renames, there and in the steps after it.
    pub fn rename_in_git_plan(&self, mut plan: GitPlan, step: u32, name: String) -> Result<GitPlan, CoreError> {
        let (dir, at, name) = (self.workdir_path()?, step as usize, name.trim().to_string());
        let fine = git(&dir, &["check-ref-format", "--branch", &name], &[]).is_ok_and(|n| n.trim() == name) && name != "HEAD";
        if !fine {
            return Err(CoreError::coded("branch_name", &[&name], format!("\"{name}\" can't be a branch's name")));
        }
        let made = |a: &GitAction| match a { GitAction::CreateBranch { name, .. } => Some(name.clone()), GitAction::RenameBranch { new_name, .. } => Some(new_name.clone()), _ => None };
        let Some(old) = plan.steps.get(at).and_then(|s| made(&s.action)) else { return Ok(plan) };
        if name == old {
            return Ok(plan);
        }
        let taken = full_name(&dir, &name).is_some_and(|f| f.starts_with("refs/heads/")) || plan.steps.iter().any(|s| made(&s.action).as_ref() == Some(&name));
        if taken {
            return Err(CoreError::coded("branch_taken", &[&name], format!("There is a branch {name} already")));
        }
        for (n, s) in plan.steps.iter_mut().enumerate().skip(at) {
            let set = |field: &mut String| if *field == old { field.clone_from(&name) };
            match &mut s.action {
                GitAction::CreateBranch { name, .. } | GitAction::RenameBranch { new_name: name, .. } if n == at => set(name),
                GitAction::Checkout { branch, remote: false } | GitAction::Merge { branch } => set(branch),
                GitAction::CreateBranch { start: Some(target), .. } | GitAction::Rebase { onto: target } | GitAction::Reset { target, .. } => set(target),
                GitAction::DeleteBranch { name } | GitAction::RenameBranch { name, .. } if *name == old => {
                    set(name);
                    break; // what has the name after this is another branch
                }
                _ => (),
            }
        }
        Ok(plan)
    }

    /// A message for the commit that step `step` makes, written by `agent` from its changes. Only for a step whose
    /// changes are there already: `files` says how many, or the commits that are joined.
    pub fn suggest_step_message(&self, plan: GitPlan, step: u32, agent: AgentKind, stop: Arc<StopSignal>) -> Result<String, CoreError> {
        let dir = self.workdir_path()?;
        let start = |rev: &str| commit_id(&dir, rev).unwrap_or_else(|| EMPTY_TREE.into());
        match plan.steps.get(step as usize).map(|s| &s.action) {
            Some(GitAction::Commit { all: true, .. }) => suggest(&dir, &[&start("HEAD"), &write_tree(&dir, &self.git_dir_path())?], &[], &agent, &stop),
            Some(GitAction::Squash { ids, .. }) if !ids.is_empty() => suggest(&dir, &[&start(&format!("{}^", ids[0])), &ids[ids.len() - 1]], &[], &agent, &stop),
            _ => suggest(&dir, &["--cached"], &[], &agent, &stop),
        }
    }
}
