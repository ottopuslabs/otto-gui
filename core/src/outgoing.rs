//! What a push would send, and the push that sends exactly that. Everything about the remote is as of the
//! last fetch; what happened there since makes the push fail, never go wrong.

use std::path::Path;

use gix::ObjectId;

use crate::{
    CoreError, RepoHandle,
    diff::FileDiff,
    history::{FileChange, changes_between, file_diff_between, plain_row},
    ops::{git, git_write},
    repo::{LogRow, ref_names},
    text::Text,
};

/// Commits listed at most; `total` and `missing_total` count all of them.
const LISTED: usize = 500;

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct Outgoing {
    /// The checked-out branch, and its newest commit.
    pub branch: String,
    pub head: String,
    /// Where it goes: the remote ("origin") and the branch there.
    pub remote: String,
    pub target: String,
    /// The branch on the remote; None when the push makes it.
    pub remote_head: Option<String>,
    /// The commits the remote gets, newest first and without a graph.
    pub commits: Vec<LogRow>,
    pub total: u32,
    /// Commits of the remote branch that aren't in this one, newest first. With any, only a forced push goes
    /// through, and it takes them off the branch there.
    pub missing: Vec<LogRow>,
    pub missing_total: u32,
    /// What all the commits together are compared with: the commit they start from, or the empty tree.
    pub base: String,
}

/// The remote a branch without one is pushed to: "origin", or the only one.
pub(crate) fn default_remote(dir: &Path) -> Result<String, CoreError> {
    let remotes = git(dir, &["remote"], &[])?;
    match remotes.lines().collect::<Vec<_>>()[..] {
        [] => Err(CoreError::coded("no_remote", &[], "This repository has no remote to push to")),
        [only] => Ok(only.to_string()),
        _ => Ok("origin".to_string()),
    }
}

struct Destination {
    remote: String,
    target: String,
    /// The branch follows no other yet.
    unfollowed: bool,
}

/// Where git would push `branch`. Its upstream may have another name, which git refuses by default
/// (a branch started from origin/main follows that): it then goes to a branch of its own name.
fn destination(dir: &Path, branch: &str) -> Result<Destination, CoreError> {
    let format = "--format=%(push)%00%(push:remotename)%00%(upstream:remotename)";
    let said = git(dir, &["for-each-ref", format, &format!("refs/heads/{branch}")], &[])?;
    // A pattern also matches what is below it: "a" is listed before "a/b", which can't both exist.
    let mut parts = said.lines().next().unwrap_or("").split('\0');
    let mut part = || parts.next().unwrap_or("").to_string();
    let (push, push_remote, upstream_remote) = (part(), part(), part());
    if let Some(target) = push.strip_prefix(&format!("refs/remotes/{push_remote}/")).filter(|_| !push_remote.is_empty()) {
        return Ok(Destination { remote: push_remote, target: target.into(), unfollowed: upstream_remote.is_empty() });
    }
    // "." is this repository: a branch that follows another local one.
    let known = [push_remote, upstream_remote.clone()].into_iter().find(|r| !r.is_empty() && r != ".");
    let remote = known.map_or_else(|| default_remote(dir), Ok)?;
    Ok(Destination { remote, target: branch.into(), unfollowed: upstream_remote.is_empty() })
}

/// The checked-out branch and its newest commit.
fn checked_out(dir: &Path) -> Result<(String, String), CoreError> {
    let name = git(dir, &["symbolic-ref", "-q", "HEAD"], &[1])?;
    let Some(branch) = name.trim().strip_prefix("refs/heads/") else {
        return Err(CoreError::coded("push_detached", &[], "No branch is checked out. Check one out to push it."));
    };
    let head = git(dir, &["rev-parse", "-q", "--verify", "HEAD"], &[1])?.trim().to_string();
    if head.is_empty() {
        return Err(CoreError::coded("push_unborn", &[branch], format!("{branch} has no commits yet")));
    }
    Ok((branch.into(), head))
}

/// `rev-list` of `range`: its count, and the newest of its commits.
fn listed(repo: &RepoHandle, dir: &Path, range: &[&str]) -> Result<(u32, Vec<LogRow>), CoreError> {
    let ids = git(dir, &[&["rev-list", "--topo-order"], range].concat(), &[])?;
    let r = repo.repo.to_thread_local();
    let refs = ref_names(&r)?;
    let head = r.head_id().ok().map(|id| id.detach());
    let rows = ids.lines().take(LISTED).map(|id| {
        let id = ObjectId::from_hex(id.as_bytes()).map_err(CoreError::git)?;
        let commit = r.find_commit(id).map_err(CoreError::git)?;
        Ok(plain_row(&Text::new(&commit.data), id, refs.get(&id), head))
    });
    Ok((ids.lines().count() as u32, rows.collect::<Result<_, CoreError>>()?))
}

/// Where the commits of `range`, which end in `head`, start: the newest commit before them, or the empty tree.
fn start(dir: &Path, head: &str, range: &[&str]) -> Result<String, CoreError> {
    let all = git(dir, &[&["rev-list", "--boundary"], range].concat(), &[])?;
    let before: Vec<&str> = all.lines().filter_map(|l| l.strip_prefix('-')).collect();
    if !before.is_empty() {
        let base = git(dir, &[&["merge-base", head], &before[..]].concat(), &[1])?;
        if let Some(id) = base.lines().next() {
            return Ok(id.to_string());
        }
    }
    Ok(git_write(dir, &["hash-object", "-w", "-t", "tree", "--stdin"], Some(""))?.trim().to_string())
}

#[uniffi::export]
impl RepoHandle {
    /// What a push of the checked-out branch sends, as of the last fetch.
    pub fn outgoing(&self) -> Result<Outgoing, CoreError> {
        let dir = self.workdir_path()?;
        let (branch, head) = checked_out(&dir)?;
        let Destination { remote, target, .. } = destination(&dir, &branch)?;
        let there = git(&dir, &["rev-parse", "-q", "--verify", &format!("refs/remotes/{remote}/{target}")], &[1])?.trim().to_string();
        let remote_head = Some(there).filter(|id| !id.is_empty());
        // A new branch brings what no branch of that remote has.
        let known = remote_head.as_ref().map_or_else(|| format!("--remotes={remote}"), String::clone);
        let range = [head.as_str(), "--not", &known];
        let (total, commits) = listed(self, &dir, &range)?;
        let (missing_total, missing) = match &remote_head {
            Some(there) => listed(self, &dir, &[there, "--not", &head])?,
            None => (0, vec![]),
        };
        let base = if total == 0 { head.clone() } else { start(&dir, &head, &range)? };
        Ok(Outgoing { branch, head, remote, target, remote_head, commits, total, missing, missing_total, base })
    }

    /// Files all the commits of `seen` change together.
    pub fn outgoing_files(&self, seen: &Outgoing) -> Result<Vec<FileChange>, CoreError> {
        changes_between(&self.workdir_path()?, &seen.base, &seen.head)
    }

    /// Diff of one file from `outgoing_files`.
    pub fn outgoing_file_diff(&self, seen: &Outgoing, file: FileChange) -> Result<FileDiff, CoreError> {
        file_diff_between(&self.workdir_path()?, &seen.base, &seen.head, &file)
    }

    /// Pushes what the user has `seen`, and nothing when the branch moved or goes elsewhere since. `force` replaces
    /// the branch there, only while it is as seen. Not undoable, see `push`.
    pub fn push_outgoing(&self, seen: &Outgoing, force: bool) -> Result<(), CoreError> {
        self.mutate("Push", |dir| {
            let now = checked_out(dir)?;
            let to = destination(dir, &now.0)?;
            if (&now.0, &now.1, &to.remote, &to.target) != (&seen.branch, &seen.head, &seen.remote, &seen.target) {
                let msg = format!("{} changed since its commits were listed. Nothing was pushed; look at them again.", seen.branch);
                return Err(CoreError::coded("push_moved", &[&seen.branch], msg));
            }
            let there = format!("refs/heads/{}", seen.target);
            let lease = format!("--force-with-lease={there}:{}", seen.remote_head.as_deref().unwrap_or(""));
            let refs = format!("refs/heads/{}:{there}", seen.branch);
            let mut args = vec!["push"];
            if force {
                args.push(&lease);
            }
            if to.unfollowed || seen.remote_head.is_none() {
                args.push("-u");
            }
            args.extend([seen.remote.as_str(), &refs]);
            git_write(dir, &args, None)?;
            Ok(vec![])
        })
    }
}
