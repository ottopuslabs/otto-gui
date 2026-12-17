//! Branches: list (with upstream and ahead/behind), checkout, create, delete. All undoable.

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
        // Longest first, so "origin/x" isn't taken for remote "origin" when a remote "origin/x" exists.
        let mut remotes: Vec<String> = git(&dir, &["remote"], &[])?.lines().map(String::from).collect();
        remotes.sort_by_key(|r| std::cmp::Reverse(r.len()));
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
            &["for-each-ref", "--sort=-v:refname", "--format=%(refname:short)%09%(objectname)%09%(*objectname)", "refs/tags"],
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
    /// if they conflict, git refuses and nothing changes.
    pub fn checkout(&self, name: String, remote: bool) -> Result<(), CoreError> {
        self.mutate(&format!("Checkout {name}"), |dir| {
            let mut undo = vec![current(dir)?];
            let local = if remote { name.split_once('/').map(|(_, b)| b).unwrap_or(&name) } else { &name };
            if remote && !local_exists(dir, local) {
                git_write(dir, &["switch", "--track", &name], None)?;
                undo.push(argv(&["branch", "-D", local]));
            } else {
                git_write(dir, &["switch", local], None)?;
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
