//! What a push would send, and pushing exactly that.

mod common;

use std::{
    fs,
    path::{Path, PathBuf},
    sync::Arc,
};

use common::*;
use otto_core::{ChangeKind, LogRow, RepoHandle};

/// A folder that goes away with the test, with an `origin` that has one commit and a clone of it.
struct Pair(PathBuf);

impl Pair {
    fn new(name: &str) -> Self {
        let top = fresh_repo(&format!("outgoing-{name}"));
        commit_file(&top, "a.txt", "a\n", "init");
        git(&top, &["clone", "-q", "--bare", ".", "origin.git"]);
        let pair = Pair(top);
        pair.clone_as("work");
        pair
    }

    fn origin(&self) -> PathBuf {
        self.0.join("origin.git")
    }

    fn work(&self) -> PathBuf {
        self.0.join("work")
    }

    fn clone_as(&self, name: &str) -> PathBuf {
        git(&self.0, &["clone", "-q", "origin.git", name]);
        let dir = self.0.join(name);
        for kv in [["user.name", "t"], ["user.email", "t@t"], ["commit.gpgsign", "false"], ["push.default", "simple"], ["maintenance.auto", "false"]] {
            git(&dir, &["config", kv[0], kv[1]]);
        }
        dir
    }

    fn open(&self) -> Arc<RepoHandle> {
        RepoHandle::open(self.work().display().to_string()).unwrap()
    }
}

impl Drop for Pair {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn names(rows: &[LogRow]) -> Vec<&str> {
    rows.iter().map(|r| r.summary.as_str()).collect()
}

fn id(dir: &Path, rev: &str) -> String {
    git_out(dir, &["rev-parse", rev]).trim().to_string()
}

#[test]
fn lists_what_the_remote_lacks_and_pushes_it() {
    let pair = Pair::new("plain");
    let (work, repo) = (pair.work(), pair.open());
    let out = repo.outgoing().unwrap();
    assert_eq!((out.total, out.missing_total, out.commits.len()), (0, 0, 0), "nothing to push");
    assert!(repo.outgoing_files(&out).unwrap().is_empty());

    commit_file(&work, "b.txt", "b\n", "second");
    commit_file(&work, "a.txt", "a\nmore\n", "third");
    let out = repo.outgoing().unwrap();
    assert_eq!((out.branch.as_str(), out.remote.as_str(), out.target.as_str()), ("main", "origin", "main"));
    assert_eq!(names(&out.commits), ["third", "second"]);
    assert_eq!((out.total, out.remote_head.clone()), (2, Some(id(&work, "origin/main"))));
    let files = repo.outgoing_files(&out).unwrap();
    assert_eq!(files.iter().map(|f| (f.path.as_str(), f.kind)).collect::<Vec<_>>(), [("a.txt", ChangeKind::Modified), ("b.txt", ChangeKind::Added)]);
    let diff = repo.outgoing_file_diff(&out, files[0].clone()).unwrap();
    assert!(diff.hunks[0].lines.iter().any(|l| l.text == "more"));

    repo.push_outgoing(&out, false).unwrap();
    assert_eq!(id(&pair.origin(), "main"), out.head);
    assert_eq!(repo.outgoing().unwrap().total, 0);
    assert_eq!(repo.undo_label(), None, "a push can't be undone");
}

#[test]
fn a_new_branch_brings_only_its_own_commits() {
    let pair = Pair::new("new");
    let (work, repo) = (pair.work(), pair.open());
    git(&work, &["switch", "-q", "-c", "topic", "--no-track"]);
    let out = repo.outgoing().unwrap();
    assert_eq!((out.remote_head, out.total), (None, 0), "without commits it can still be made there");

    commit_file(&work, "t.txt", "t\n", "topic work");
    // main went on, was pushed, and came into the branch: those commits are on the remote already.
    git(&work, &["switch", "-q", "main"]);
    commit_file(&work, "m.txt", "m\n", "main work");
    git(&work, &["push", "-q", "origin", "main"]);
    git(&work, &["switch", "-q", "topic"]);
    git(&work, &["merge", "-q", "--no-edit", "main"]);
    let out = repo.outgoing().unwrap();
    assert_eq!(names(&out.commits), ["Merge branch 'main' into topic", "topic work"]);
    let files = repo.outgoing_files(&out).unwrap();
    assert_eq!(files.iter().map(|f| f.path.as_str()).collect::<Vec<_>>(), ["t.txt"]);

    repo.push_outgoing(&out, false).unwrap();
    assert_eq!(id(&pair.origin(), "topic"), out.head);
    assert_eq!(git_out(&work, &["rev-parse", "--abbrev-ref", "topic@{u}"]).trim(), "origin/topic");
}

#[test]
fn an_upstream_of_another_name_is_left_alone() {
    let pair = Pair::new("mismatch");
    let (work, repo) = (pair.work(), pair.open());
    git(&work, &["switch", "-q", "-c", "topic", "--track", "origin/main"]);
    commit_file(&work, "t.txt", "t\n", "topic work");
    let out = repo.outgoing().unwrap();
    assert_eq!((out.target.as_str(), out.remote_head.as_deref()), ("topic", None));
    let main = id(&pair.origin(), "main");
    repo.push_outgoing(&out, false).unwrap();
    assert_eq!((id(&pair.origin(), "main"), id(&pair.origin(), "topic")), (main, out.head));

    // Unless the user told git to push to the upstream.
    git(&work, &["branch", "-q", "--set-upstream-to=origin/main"]);
    git(&work, &["config", "push.default", "upstream"]);
    assert_eq!(repo.outgoing().unwrap().target, "main");
}

#[test]
fn goes_to_origin_or_where_git_was_told() {
    let pair = Pair::new("remotes");
    let (work, repo) = (pair.work(), pair.open());
    git(&pair.0, &["init", "-q", "--bare", "fork.git"]);
    git(&work, &["remote", "add", "a-fork", pair.0.join("fork.git").to_str().unwrap()]);
    git(&work, &["switch", "-q", "-c", "topic", "--no-track"]);
    commit_file(&work, "t.txt", "t\n", "topic work");
    assert_eq!(repo.outgoing().unwrap().remote, "origin");

    git(&work, &["config", "remote.pushDefault", "a-fork"]);
    let out = repo.outgoing().unwrap();
    assert_eq!((out.remote.as_str(), names(&out.commits)), ("a-fork", vec!["topic work", "init"]), "the fork has nothing yet");
    assert_eq!(repo.outgoing_files(&out).unwrap().len(), 2, "compared with the empty tree");
    repo.push_outgoing(&out, false).unwrap();
    assert_eq!(id(&pair.0.join("fork.git"), "topic"), out.head);
}

#[test]
fn names_the_commits_a_forced_push_removes() {
    let pair = Pair::new("force");
    let (work, repo) = (pair.work(), pair.open());
    let other = pair.clone_as("other");
    commit_file(&other, "o.txt", "o\n", "theirs");
    git(&other, &["push", "-q"]);
    commit_file(&work, "w.txt", "w\n", "mine");
    // Not fetched yet: neither push goes through, and nothing is lost.
    let out = repo.outgoing().unwrap();
    assert_eq!(out.missing_total, 0);
    assert!(repo.push_outgoing(&out, false).is_err());
    assert!(repo.push_outgoing(&out, true).is_err());

    repo.fetch().unwrap();
    // What was seen before the fetch doesn't show them: still refused.
    assert!(repo.push_outgoing(&out, true).is_err());
    let out = repo.outgoing().unwrap();
    assert_eq!((names(&out.commits), names(&out.missing), out.missing_total), (vec!["mine"], vec!["theirs"], 1));
    assert_eq!(repo.outgoing_files(&out).unwrap().len(), 1, "without what only the remote has");
    assert!(repo.push_outgoing(&out, false).is_err());
    repo.push_outgoing(&out, true).unwrap();
    assert_eq!(id(&pair.origin(), "main"), out.head);
}

#[test]
fn a_branch_that_moved_is_not_pushed() {
    let pair = Pair::new("moved");
    let (work, repo) = (pair.work(), pair.open());
    commit_file(&work, "b.txt", "b\n", "seen");
    let out = repo.outgoing().unwrap();
    commit_file(&work, "c.txt", "c\n", "unseen");
    let e = repo.push_outgoing(&out, false).unwrap_err().to_string();
    assert!(e.contains("Nothing was pushed"), "{e}");
    assert_eq!(id(&pair.origin(), "main"), id(&work, "HEAD~2"));
}

#[test]
fn says_why_there_is_nothing_to_push() {
    let dir = fresh_repo("outgoing-none");
    let repo = RepoHandle::open(dir.display().to_string()).unwrap();
    let why = || repo.outgoing().unwrap_err().to_string();
    assert!(why().contains("no commits"), "{}", why());
    commit_file(&dir, "a.txt", "a\n", "init");
    assert!(why().contains("no remote"), "{}", why());
    git(&dir, &["checkout", "-q", "--detach"]);
    assert!(why().contains("No branch"), "{}", why());
    fs::remove_dir_all(&dir).unwrap();
}
