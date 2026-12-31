//! fetch, pull and push when things go wrong: no remote, several remotes, rejected pushes.

mod common;

use std::{fs, path::PathBuf};

use common::*;
use otto_core::RepoHandle;

/// A bare `origin` plus a clone of it with one commit pushed. Returns (origin, clone).
fn origin_and_clone(name: &str) -> (PathBuf, PathBuf) {
    let seed = fresh_repo(&format!("{name}-seed"));
    commit_file(&seed, "a.txt", "a", "init");
    let origin = seed.with_extension("git");
    let work = seed.with_extension("work");
    for d in [&origin, &work] {
        let _ = fs::remove_dir_all(d);
    }
    let parent = seed.parent().unwrap();
    git(parent, &["clone", "-q", "--bare", seed.to_str().unwrap(), origin.to_str().unwrap()]);
    git(parent, &["clone", "-q", origin.to_str().unwrap(), work.to_str().unwrap()]);
    for kv in [["user.name", "t"], ["user.email", "t@t"], ["commit.gpgsign", "false"], ["pull.ff", "only"]] {
        git(&work, &["config", kv[0], kv[1]]);
    }
    fs::remove_dir_all(&seed).unwrap();
    (origin, work)
}

fn clone_of(origin: &std::path::Path, suffix: &str) -> PathBuf {
    let dir = origin.with_extension(suffix);
    let _ = fs::remove_dir_all(&dir);
    git(origin.parent().unwrap(), &["clone", "-q", origin.to_str().unwrap(), dir.to_str().unwrap()]);
    for kv in [["user.name", "t"], ["user.email", "t@t"], ["commit.gpgsign", "false"], ["pull.ff", "only"]] {
        git(&dir, &["config", kv[0], kv[1]]);
    }
    dir
}

#[test]
fn push_without_a_remote_says_so_and_changes_nothing() {
    let tmp = fresh_repo("sync-noremote");
    commit_file(&tmp, "a.txt", "a", "init");
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let e = repo.push(false).unwrap_err().to_string();
    assert!(e.contains("no remote"), "{e}");
    assert_eq!(repo.undo_label(), None, "a failed push leaves no entry");
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn first_push_with_several_remotes_goes_to_origin() {
    let (origin, work) = origin_and_clone("sync-multi");
    let other = work.with_extension("other.git");
    let _ = fs::remove_dir_all(&other);
    git(work.parent().unwrap(), &["init", "-q", "--bare", other.to_str().unwrap()]);
    // Listed first alphabetically too, so "the first remote" would be the wrong pick.
    git(&work, &["remote", "add", "a-mirror", other.to_str().unwrap()]);
    let repo = RepoHandle::open(work.display().to_string()).unwrap();
    repo.create_branch("topic".into(), None, true).unwrap();
    repo.push(false).unwrap();
    assert!(!git_out(&origin, &["branch", "--list", "topic"]).is_empty());
    assert!(git_out(&other, &["branch", "--list", "topic"]).is_empty(), "the other remote is untouched");
    for d in [&origin, &work, &other] {
        fs::remove_dir_all(d).unwrap();
    }
}

#[test]
fn first_push_with_one_remote_not_called_origin_uses_it() {
    let (origin, work) = origin_and_clone("sync-renamed");
    git(&work, &["remote", "rename", "origin", "upstream"]);
    commit_file(&work, "b.txt", "b", "second");
    git(&work, &["branch", "--unset-upstream"]);
    let repo = RepoHandle::open(work.display().to_string()).unwrap();
    repo.push(false).unwrap();
    assert_eq!(git_out(&origin, &["rev-parse", "main"]), git_out(&work, &["rev-parse", "HEAD"]));
    for d in [&origin, &work] {
        fs::remove_dir_all(d).unwrap();
    }
}

#[test]
fn rejected_push_keeps_local_commits_and_force_needs_a_fetch_first() {
    let (origin, a) = origin_and_clone("sync-reject");
    let b = clone_of(&origin, "b");
    let (ra, rb) = (RepoHandle::open(a.display().to_string()).unwrap(), RepoHandle::open(b.display().to_string()).unwrap());

    commit_file(&b, "b.txt", "from b", "b's work");
    rb.push(false).unwrap();
    let theirs = git_out(&origin, &["rev-parse", "main"]);

    commit_file(&a, "a2.txt", "from a", "a's work");
    let mine = git_out(&a, &["rev-parse", "HEAD"]);
    assert!(ra.push(false).is_err(), "plain push of a diverged branch is rejected");
    assert_eq!(git_out(&origin, &["rev-parse", "main"]), theirs);
    assert_eq!(git_out(&a, &["rev-parse", "HEAD"]), mine, "local commit is still there");

    // A has not seen b's commit, so overwriting it would lose work: the lease refuses.
    assert!(ra.push(true).is_err());
    assert_eq!(git_out(&origin, &["rev-parse", "main"]), theirs);

    // After fetching, the user has seen it and may overwrite on purpose.
    ra.fetch().unwrap();
    ra.push(true).unwrap();
    assert_eq!(git_out(&origin, &["rev-parse", "main"]), mine);
    for d in [&origin, &a, &b] {
        fs::remove_dir_all(d).unwrap();
    }
}

#[test]
fn pull_that_cannot_fast_forward_fails_and_leaves_the_branch_alone() {
    let (origin, a) = origin_and_clone("sync-diverged");
    let b = clone_of(&origin, "b");
    let (ra, rb) = (RepoHandle::open(a.display().to_string()).unwrap(), RepoHandle::open(b.display().to_string()).unwrap());
    commit_file(&b, "b.txt", "b", "b's work");
    rb.push(false).unwrap();
    commit_file(&a, "a2.txt", "a", "a's work");
    let mine = git_out(&a, &["rev-parse", "HEAD"]);

    assert!(ra.pull().is_err(), "pull.ff=only refuses to merge");
    assert_eq!(git_out(&a, &["rev-parse", "HEAD"]), mine);
    assert_eq!(ra.undo_label(), None, "nothing happened, so nothing to undo");
    for d in [&origin, &a, &b] {
        fs::remove_dir_all(d).unwrap();
    }
}

#[test]
fn a_pull_without_a_chosen_strategy_merges_when_both_sides_have_commits() {
    let (origin, a) = origin_and_clone("sync-nostrategy");
    let b = clone_of(&origin, "b");
    let (ra, rb) = (RepoHandle::open(a.display().to_string()).unwrap(), RepoHandle::open(b.display().to_string()).unwrap());
    commit_file(&b, "b.txt", "b", "b's work");
    rb.push(false).unwrap();
    commit_file(&a, "a2.txt", "a", "a's work");
    let mine = git_out(&a, &["rev-parse", "HEAD"]);

    git(&a, &["config", "--unset", "pull.ff"]);
    ra.pull().unwrap();
    assert!(a.join("b.txt").exists() && a.join("a2.txt").exists());
    ra.undo().unwrap();
    assert_eq!(git_out(&a, &["rev-parse", "HEAD"]), mine);
    for d in [&origin, &a, &b] {
        fs::remove_dir_all(d).unwrap();
    }
}

#[test]
fn a_pull_that_stops_on_conflicts_says_in_which_files() {
    let (origin, a) = origin_and_clone("sync-conflict");
    let b = clone_of(&origin, "b");
    let (ra, rb) = (RepoHandle::open(a.display().to_string()).unwrap(), RepoHandle::open(b.display().to_string()).unwrap());
    commit_file(&b, "same.txt", "theirs", "b's work");
    rb.push(false).unwrap();
    commit_file(&a, "same.txt", "mine", "a's work");
    git(&a, &["config", "--unset", "pull.ff"]);

    // Once with the fetch's progress on stderr, once with nothing there.
    let said = ra.pull().unwrap_err().to_string();
    assert!(said.contains("CONFLICT (add/add): Merge conflict in same.txt"), "{said}");
    git(&a, &["merge", "--abort"]);
    let said = ra.pull().unwrap_err().to_string();
    assert!(said.contains("CONFLICT (add/add): Merge conflict in same.txt"), "{said}");
    for d in [&origin, &a, &b] {
        fs::remove_dir_all(d).unwrap();
    }
}

#[test]
fn fetch_and_pull_report_an_unreachable_remote_and_pull_without_upstream_fails() {
    let tmp = fresh_repo("sync-gone");
    commit_file(&tmp, "a.txt", "a", "init");
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    assert!(repo.pull().is_err(), "no upstream to pull from");
    git(&tmp, &["remote", "add", "origin", tmp.with_extension("missing").to_str().unwrap()]);
    assert!(repo.fetch().is_err());
    assert_eq!(repo.undo_label(), None);
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn fetch_prunes_branches_deleted_on_the_remote() {
    let (origin, a) = origin_and_clone("sync-prune");
    let b = clone_of(&origin, "b");
    let (ra, rb) = (RepoHandle::open(a.display().to_string()).unwrap(), RepoHandle::open(b.display().to_string()).unwrap());
    rb.create_branch("gone-soon".into(), None, true).unwrap();
    rb.push(false).unwrap();
    ra.fetch().unwrap();
    assert!(ra.branches().unwrap().iter().any(|x| x.name == "origin/gone-soon"));
    git(&origin, &["update-ref", "-d", "refs/heads/gone-soon"]);
    ra.fetch().unwrap();
    assert!(!ra.branches().unwrap().iter().any(|x| x.name == "origin/gone-soon"));
    for d in [&origin, &a, &b] {
        fs::remove_dir_all(d).unwrap();
    }
}
