//! Worktrees that are locked, gone from disk, already in use or detached.

mod common;

use std::{fs, path::Path};

use common::*;
use otto_core::{CoreError, RepoHandle};

/// A repo with one commit and a linked worktree on `agent/x`. Returns (main, linked path).
fn with_linked(name: &str) -> (std::path::PathBuf, String) {
    let tmp = fresh_repo(name);
    commit_file(&tmp, "a.txt", "a", "init");
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let path = repo.default_worktree_path("agent/x".into()).unwrap();
    let _ = fs::remove_dir_all(Path::new(&path).parent().unwrap());
    repo.add_worktree(path.clone(), "agent/x".into(), true, None).unwrap();
    (tmp, path)
}

fn cleanup(main: &Path, linked: &str) {
    fs::remove_dir_all(main).unwrap();
    let _ = fs::remove_dir_all(Path::new(linked).parent().unwrap());
}

#[test]
fn a_locked_worktree_is_shown_as_locked_and_cannot_be_removed() {
    let (tmp, path) = with_linked("wt-locked");
    git(&tmp, &["worktree", "lock", "--reason", "on a USB stick", &path]);
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    assert!(repo.worktrees().unwrap()[1].locked);

    assert!(repo.remove_worktree(path.clone(), false).is_err());
    assert!(repo.remove_worktree(path.clone(), true).is_err(), "a single --force doesn't override a lock");
    assert!(Path::new(&path).exists(), "the checkout is still there");
    assert_eq!(repo.undo_label().as_deref(), Some("Add Worktree agent/x"), "failed removals leave no entry");

    git(&tmp, &["worktree", "unlock", &path]);
    assert!(!repo.worktrees().unwrap()[1].locked);
    repo.remove_worktree(path.clone(), false).unwrap();
    cleanup(&tmp, &path);
}

#[test]
fn a_worktree_whose_folder_was_deleted_is_prunable_and_can_still_be_removed() {
    let (tmp, path) = with_linked("wt-missing");
    fs::remove_dir_all(&path).unwrap();
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let rows = repo.worktrees().unwrap();
    assert_eq!(rows.len(), 2);
    assert!(rows[1].prunable && !rows[0].prunable);
    assert_eq!(rows[1].branch.as_deref(), Some("agent/x"), "its branch is still known");

    repo.remove_worktree(path.clone(), false).unwrap();
    assert_eq!(repo.worktrees().unwrap().len(), 1);
    assert!(git_out(&tmp, &["branch", "--list", "agent/x"]).contains("agent/x"), "the branch and its commits stay");
    cleanup(&tmp, &path);
}

#[test]
fn refuses_what_is_not_a_removable_worktree() {
    let (tmp, path) = with_linked("wt-refuse");
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let main = tmp.canonicalize().unwrap().display().to_string();
    let e = repo.remove_worktree("/nowhere/else".into(), false).unwrap_err().to_string();
    assert!(e.contains("is not a worktree"), "{e}");
    let e = repo.remove_worktree(main, true).unwrap_err().to_string();
    assert!(e.contains("can't be removed"), "{e}");
    assert!(Path::new(&path).exists());
    cleanup(&tmp, &path);
}

#[test]
fn add_refuses_a_branch_that_is_checked_out_elsewhere_or_a_taken_folder() {
    let (tmp, path) = with_linked("wt-add");
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let other = format!("{path}-again");
    assert!(repo.add_worktree(other.clone(), "agent/x".into(), false, None).is_err(), "one branch, one checkout");
    assert!(!Path::new(&other).exists());

    fs::create_dir_all(format!("{other}/in-the-way")).unwrap();
    fs::write(format!("{other}/in-the-way/f"), "mine").unwrap();
    assert!(repo.add_worktree(other.clone(), "agent/y".into(), true, None).is_err(), "a folder with files in it isn't taken over");
    assert_eq!(fs::read_to_string(format!("{other}/in-the-way/f")).unwrap(), "mine");
    assert_eq!(repo.worktrees().unwrap().len(), 2);
    assert_eq!(repo.undo_label().as_deref(), Some("Add Worktree agent/x"));
    let _ = fs::remove_dir_all(&other);
    cleanup(&tmp, &path);
}

#[test]
fn adding_from_a_start_point_and_removing_a_detached_worktree_restores_it_detached() {
    let tmp = fresh_repo("wt-detached");
    commit_file(&tmp, "a.txt", "a", "first");
    let first = git_out(&tmp, &["rev-parse", "HEAD"]);
    commit_file(&tmp, "a.txt", "b", "second");
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let path = repo.default_worktree_path("old".into()).unwrap();
    let _ = fs::remove_dir_all(Path::new(&path).parent().unwrap());

    repo.add_worktree(path.clone(), "old".into(), true, Some(first.trim().into())).unwrap();
    assert_eq!(git_out(Path::new(&path), &["rev-parse", "HEAD"]), first, "branch starts at the given commit");

    // Detach it, then remove: undo must bring back the same commit, not a branch.
    git(Path::new(&path), &["checkout", "-q", "--detach"]);
    let row = repo.worktrees().unwrap().remove(1);
    assert!(row.branch.is_none() && row.head == first.trim());
    repo.remove_worktree(path.clone(), false).unwrap();
    repo.undo().unwrap();
    let back = repo.worktrees().unwrap().remove(1);
    assert!(back.branch.is_none() && back.head == first.trim(), "{back:?}");
    cleanup(&tmp, &path);
}

#[test]
fn a_refused_add_leaves_no_branch_behind_so_the_retry_works() {
    let (tmp, path) = with_linked("wt-retry");
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let taken = format!("{path}-taken");
    fs::create_dir_all(&taken).unwrap();
    fs::write(format!("{taken}/f"), "mine").unwrap();
    assert!(repo.add_worktree(taken.clone(), "agent/y".into(), true, None).is_err());
    assert!(git_out(&tmp, &["branch", "--list", "agent/y"]).is_empty(), "no stray branch after the failure");

    fs::remove_dir_all(&taken).unwrap();
    repo.add_worktree(taken.clone(), "agent/y".into(), true, None).unwrap();
    assert_eq!(repo.worktrees().unwrap().len(), 3);
    // An existing branch is not ours to delete when the add fails.
    git(&tmp, &["branch", "keep-me"]);
    assert!(repo.add_worktree(taken.clone(), "keep-me".into(), false, None).is_err());
    assert!(git_out(&tmp, &["branch", "--list", "keep-me"]).contains("keep-me"));
    let _ = fs::remove_dir_all(&taken);
    cleanup(&tmp, &path);
}

/// Git has a branch checked out in one place at a time: the error says where, also through the remote's branch.
#[test]
fn a_branch_open_in_another_worktree_is_not_checked_out_twice() {
    let (tmp, path) = with_linked("wt-held");
    git(&tmp, &["update-ref", "refs/remotes/origin/agent/x", "HEAD"]);
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let before = repo.head_name().unwrap();
    for (name, remote) in [("agent/x", false), ("origin/agent/x", true)] {
        match repo.checkout(name.into(), remote).unwrap_err() {
            CoreError::Coded { code, args, .. } => {
                assert_eq!(code, "branch_in_worktree");
                assert_eq!(args[0], "agent/x");
                assert_eq!(fs::canonicalize(&args[1]).unwrap(), fs::canonicalize(&path).unwrap());
            }
            e => panic!("{e:?}"),
        }
    }
    assert_eq!(repo.head_name().unwrap(), before);
    assert_eq!(repo.undo_label().as_deref(), Some("Add Worktree agent/x"), "a refused checkout leaves no entry");

    // Its folder is gone: the branch is free once the entry is removed.
    fs::remove_dir_all(&path).unwrap();
    assert!(repo.checkout("agent/x".into(), false).is_err());
    let gone = repo.worktrees().unwrap().into_iter().find(|w| w.prunable).unwrap();
    repo.remove_worktree(gone.path, false).unwrap();
    repo.checkout("agent/x".into(), false).unwrap();
    assert_eq!(repo.head_name().unwrap(), "agent/x");
    cleanup(&tmp, &path);
}
