//! Branches: list (with upstream and ahead/behind), checkout, create, rename, delete. All undoable,
//! except on a remote: what is deleted there is gone for everybody.

use std::path::Path;

use crate::{
    CoreError, RepoHandle,
    ops::{git, git_write},
    write::argv,
};

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BranchRow {
    /// Short name: "main", or "origin/main" for remote branches.
    pub name: String,
    pub remote: bool,
    /// For a remote branch, the remote it belongs to ("origin").
    pub remote_name: Option<String>,
    pub is_head: bool,
    pub id: String,
    pub upstream: Option<String>,
    pub ahead: u32,
    pub behind: u32,
    /// The upstream was deleted on the remote.
    pub gone: bool,
}

/// How to get back to where HEAD is now: the branch name, or the commit when detached.
fn current(dir: &Path) -> Result<Vec<String>, CoreError> {
    let branch = git(dir, &["symbolic-ref", "-q", "--short", "HEAD"], &[1])?.trim().to_string();
    if !branch.is_empty() {
        return Ok(argv(&["switch", &branch]));
    }
    let id = git(dir, &["rev-parse", "HEAD"], &[])?.trim().to_string();
    Ok(argv(&["switch", "--detach", &id]))
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TagRow {
    pub name: String,
    /// The commit (annotated tags are peeled).
    pub id: String,
}

fn local_exists(dir: &Path, name: &str) -> bool {
    git(dir, &["show-ref", "--verify", "-q", &format!("refs/heads/{name}")], &[]).is_ok()
}

/// The remotes, longest name first, so "origin/x" isn't taken for remote "origin" when a remote "origin/x" exists.
pub(crate) fn remotes(dir: &Path) -> Result<Vec<String>, CoreError> {
    let mut remotes: Vec<String> = git(dir, &["remote"], &[])?.lines().map(String::from).collect();
    remotes.sort_by_key(|r| std::cmp::Reverse(r.len()));
    Ok(remotes)
}

/// A branch on a remote, as of the last fetch.
struct RemoteBranch {
    remote: String,
    branch: String,
    id: String,
}

impl RemoteBranch {
    /// From its short name, "origin/feat".
    fn find(dir: &Path, name: &str) -> Result<Self, CoreError> {
        let id = git(dir, &["rev-parse", "--verify", &format!("refs/remotes/{name}")], &[])?.trim().to_string();
        remotes(dir)?
            .into_iter()
            .find_map(|remote| {
                let branch = name.strip_prefix(&remote)?.strip_prefix('/')?.to_string();
                Some(Self { remote, branch, id: id.clone() })
            })
            .ok_or_else(|| CoreError::Git { msg: format!("{name} is not a branch on a remote") })
    }

    /// The upstream of local branch `name`.
    fn upstream_of(dir: &Path, name: &str) -> Result<Self, CoreError> {
        let full = git(dir, &["for-each-ref", "--format=%(upstream)", &format!("refs/heads/{name}")], &[])?;
        match full.trim().strip_prefix("refs/remotes/") {
            Some(upstream) => Self::find(dir, upstream),
            None => Err(CoreError::Git { msg: format!("{name} has no branch on a remote") }),
        }
    }

    /// Pushes `id` to `branch`, or deletes it when `id` is empty, only if the remote still has it at
    /// `expected` (empty: doesn't have it). The remote checks and changes it in one step.
    fn push(&self, dir: &Path, id: &str, branch: &str, expected: &str, stale: &str) -> Result<(), CoreError> {
        let to = format!("refs/heads/{branch}");
        let lease = format!("--force-with-lease={to}:{expected}");
        match git_write(dir, &["push", "--no-follow-tags", &lease, &self.remote, &format!("{id}:{to}")], None) {
            Err(CoreError::Git { msg }) if msg.contains("(stale info)") => Err(CoreError::Git { msg: stale.into() }),
            other => other.map(drop),
        }
    }

    fn delete(&self, dir: &Path) -> Result<(), CoreError> {
        let name = self.name();
        let stale = format!("{name} was not deleted: it has changed on {} since the last fetch. Fetch to see what is new.", self.remote);
        self.push(dir, "", &self.branch, &self.id, &stale)
    }

    fn name(&self) -> String {
        format!("{}/{}", self.remote, self.branch)
    }
}

/// Deletes `branch` on `remote` if it is still at commit `id` there.
pub(crate) fn delete_on_remote(dir: &Path, remote: &str, branch: &str, id: &str) -> Result<(), CoreError> {
    RemoteBranch { remote: remote.into(), branch: branch.into(), id: id.into() }.delete(dir)
}

/// `git branch -m`, which takes the upstream setting along. Returns the command that undoes it.
fn rename(dir: &Path, from: &str, to: &str) -> Result<Vec<String>, CoreError> {
    // On a case-insensitive disk "Feat" seems to exist already when renaming "feat", and only -M gets
    // past that. It overwrites, so only when no other branch has the new name.
    let same = from != to && from.to_lowercase() == to.to_lowercase() && local_exists(dir, to);
    let taken = || git(dir, &["for-each-ref", "--format=%(refname:lstrip=2)", "refs/heads"], &[]).map(|l| l.lines().any(|b| b == to));
    let flag = if same && !taken()? { "-M" } else { "-m" };
    git_write(dir, &["branch", flag, "--", from, to], None)?;
    Ok(argv(&["branch", flag, "--", to, from]))
}

fn parse_track(track: &str) -> (u32, u32, bool) {
    let n = |word: &str| {
        track.split(", ").find_map(|p| p.strip_prefix(word)).and_then(|v| v.trim().parse().ok()).unwrap_or(0)
    };
    (n("ahead "), n("behind "), track == "gone")
}

#[uniffi::export]
impl RepoHandle {
    /// Local branches, then remote branches, each sorted by name.
    pub fn branches(&self) -> Result<Vec<BranchRow>, CoreError> {
        let dir = self.workdir_path()?;
        let remotes = remotes(&dir)?;
        let out = git(
            &dir,
            &[
                "for-each-ref",
                "--format=%(refname)%09%(objectname)%09%(HEAD)%09%(upstream:short)%09%(upstream:track,nobracket)",
                "refs/heads",
                "refs/remotes",
            ],
            &[],
        )?;
        Ok(out
            .lines()
            .filter_map(|l| {
                let f: Vec<&str> = l.split('\t').collect();
                let (refname, id, head, upstream, track) = (f.first()?, f.get(1)?, f.get(2)?, f.get(3)?, f.get(4).unwrap_or(&""));
                let (name, remote) = match refname.strip_prefix("refs/heads/") {
                    Some(n) => (n, false),
                    None => (refname.strip_prefix("refs/remotes/")?, true),
                };
                if remote && name.ends_with("/HEAD") {
                    return None;
                }
                let (ahead, behind, gone) = parse_track(track);
                Some(BranchRow {
                    name: name.into(),
                    remote,
                    remote_name: remote.then(|| remotes.iter().find(|r| name.starts_with(&format!("{r}/"))).cloned()).flatten(),
                    is_head: *head == "*",
                    id: id.to_string(),
                    upstream: (!upstream.is_empty()).then(|| upstream.to_string()),
                    ahead,
                    behind,
                    gone,
                })
            })
            .collect())
    }

    /// Tags, newest version first, with the commit each one points at.
    pub fn tags(&self) -> Result<Vec<TagRow>, CoreError> {
        let out = git(
            &self.workdir_path()?,
            &["for-each-ref", "--sort=-v:refname", "--format=%(refname:lstrip=2)%09%(objectname)%09%(*objectname)", "refs/tags"],
            &[],
        )?;
        Ok(out
            .lines()
            .filter_map(|l| {
                let mut f = l.split('\t');
                let (name, id, peeled) = (f.next()?, f.next()?, f.next().unwrap_or(""));
                Some(TagRow { name: name.into(), id: if peeled.is_empty() { id } else { peeled }.into() })
            })
            .collect())
    }

    /// Switches to `name`. For a remote branch ("origin/feat") switches to the local branch of the
    /// same name, creating it to track the remote one if needed. Local changes are carried over;
    /// if they conflict, git refuses and nothing changes. The same for a branch that another
    /// worktree has checked out (`branch_in_worktree`, with the branch and the folder).
    pub fn checkout(&self, name: String, remote: bool) -> Result<(), CoreError> {
        self.mutate(&format!("Checkout {name}"), |dir| {
            let mut undo = vec![current(dir)?];
            let local = if remote { name.split_once('/').map(|(_, b)| b).unwrap_or(&name) } else { &name };
            if remote && !local_exists(dir, local) {
                git_write(dir, &["switch", "--track", &name], None)?;
                undo.push(argv(&["branch", "-D", local]));
            } else {
                git_write(dir, &["switch", local], None).map_err(|e| self.in_worktree(local).unwrap_or(e))?;
            }
            Ok(undo)
        })
    }

    /// Creates `name` at `start` (default HEAD), optionally switching to it.
    pub fn create_branch(&self, name: String, start: Option<String>, checkout: bool) -> Result<(), CoreError> {
        self.mutate(&format!("Create Branch {name}"), |dir| {
            let mut undo = Vec::new();
            let mut args = if checkout {
                undo.push(current(dir)?);
                vec!["switch", "-c", &name]
            } else {
                vec!["branch", &name]
            };
            if let Some(s) = &start {
                args.push(s);
            }
            git_write(dir, &args, None)?;
            undo.push(argv(&["branch", "-D", &name]));
            Ok(undo)
        })
    }

    /// Deletes local branch `name`. Without `force`, git refuses if it isn't merged.
    // ponytail: undo recreates the branch at the same commit, but not its upstream setting.
    pub fn delete_branch(&self, name: String, force: bool) -> Result<(), CoreError> {
        self.mutate(&format!("Delete Branch {name}"), |dir| {
            let id = git(dir, &["rev-parse", "--verify", &format!("refs/heads/{name}")], &[])?.trim().to_string();
            git_write(dir, &["branch", if force { "-D" } else { "-d" }, &name], None)?;
            Ok(vec![argv(&["branch", &name, &id])])
        })
    }

    /// Renames local branch `name`, checked out or not; its upstream setting goes along. With
    /// `remote`, its upstream gets the new name too, which is not undoable (see push).
    pub fn rename_branch(&self, name: String, new_name: String, remote: bool) -> Result<(), CoreError> {
        let mut unfinished = None;
        self.mutate(&format!("Rename {name} to {new_name}"), |dir| {
            let old = if remote { Some(RemoteBranch::upstream_of(dir, &name)?) } else { None };
            let undo = rename(dir, &name, &new_name)?;
            let Some(old) = old else { return Ok(vec![undo]) };
            // The commit the remote has, not ours: commits not pushed yet stay here, and ones not
            // pulled yet aren't lost with the old name.
            let stale = format!("{} already has a branch named {new_name}", old.remote);
            if let Err(e) = old.push(dir, &old.id, &new_name, "", &stale) {
                rename(dir, &new_name, &name)?;
                return Err(e);
            }
            let moved = git_write(dir, &["config", &format!("branch.{new_name}.merge"), &format!("refs/heads/{new_name}")], None)
                .and_then(|_| old.delete(dir));
            match moved {
                // On a case-insensitive disk "origin/feat" took "origin/Feat" along: put it back
                // (the next fetch would too, so a failure doesn't matter).
                Ok(()) => drop(git_write(dir, &["update-ref", &format!("refs/remotes/{}/{new_name}", old.remote), &old.id], None)),
                Err(e) => {
                    let place = &old.remote;
                    unfinished = Some(format!("{name} is now {new_name}, here and on {place}, but {} is still there:\n\n{e}", old.name()));
                }
            }
            Ok(vec![])
        })?;
        unfinished.map_or(Ok(()), |msg| Err(CoreError::Git { msg }))
    }

    /// Deletes a branch ("origin/feat") on its remote, unless it has changed there since the last
    /// fetch. Not undoable (see push).
    pub fn delete_remote_branch(&self, name: String) -> Result<(), CoreError> {
        self.mutate(&format!("Delete {name}"), |dir| {
            RemoteBranch::find(dir, &name)?.delete(dir)?;
            Ok(vec![])
        })
    }

    /// `delete_branch`, then its upstream on the remote. Undo brings back the local branch only.
    pub fn delete_branch_and_upstream(&self, name: String, force: bool) -> Result<(), CoreError> {
        let mut unfinished = None;
        self.mutate(&format!("Delete Branch {name}"), |dir| {
            let upstream = RemoteBranch::upstream_of(dir, &name)?;
            let id = git(dir, &["rev-parse", "--verify", &format!("refs/heads/{name}")], &[])?.trim().to_string();
            // `branch -d` is content when the upstream has the commits, but that goes as well.
            let unmerged = |id: &String| git(dir, &["merge-base", "--is-ancestor", id, "HEAD"], &[]).is_err();
            if !force && [&id, &upstream.id].into_iter().any(unmerged) {
                let msg = format!("{name} is not fully merged into the current branch. Force Delete deletes it anyway.");
                return Err(CoreError::coded("not_merged", &[&name], msg));
            }
            git_write(dir, &["branch", "-D", &name], None)?;
            match upstream.delete(dir) {
                Ok(()) => self.log_op(&format!("Delete {}", upstream.name()), vec![])?,
                Err(e) => unfinished = Some(format!("{name} was deleted here, but not on {}:\n\n{e}", upstream.remote)),
            }
            Ok(vec![argv(&["branch", &name, &id])])
        })?;
        unfinished.map_or(Ok(()), |msg| Err(CoreError::Git { msg }))
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn parse_track() {
        assert_eq!(super::parse_track("ahead 2, behind 3"), (2, 3, false));
        assert_eq!(super::parse_track("behind 1"), (0, 1, false));
        assert_eq!(super::parse_track("gone"), (0, 0, true));
        assert_eq!(super::parse_track(""), (0, 0, false));
    }
}
