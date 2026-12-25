//! Worktrees that are locked, gone from disk, already in use or detached.

mod common;

use std::{fs, path::Path};

use common::*;
use otto_core::{CoreError, RepoHandle, WorktreePlan, WorktreeState};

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

/// The linked worktree of `with_linked` with one commit of its own, a staged, an unstaged, a new, a renamed and an ignored file.
fn with_work(name: &str) -> (std::path::PathBuf, String, std::sync::Arc<RepoHandle>) {
    let (tmp, path) = with_linked(name);
    let wt = Path::new(&path);
    for f in ["b.txt", "old.txt", ".gitignore"] {
        fs::write(wt.join(f), format!("{}\n", if f == ".gitignore" { ".env\nbuild/" } else { f }.repeat(3))).unwrap();
    }
    git(wt, &["add", "-A"]);
    git(wt, &["commit", "-q", "-m", "work"]);
    fs::write(wt.join("a.txt"), "staged").unwrap();
    git(wt, &["add", "a.txt"]);
    git(wt, &["mv", "old.txt", "new name.txt"]);
    fs::write(wt.join("b.txt"), "unstaged").unwrap();
    fs::create_dir_all(wt.join("build")).unwrap();
    for f in ["c.txt", ".env", "build/out"] {
        fs::write(wt.join(f), "x").unwrap();
    }
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    (tmp, path, repo)
}

fn seen(repo: &RepoHandle) -> WorktreeState {
    repo.worktree_states().unwrap().remove(0)
}

fn plan(seen: WorktreeState, paths: &[&str]) -> WorktreePlan {
    let paths = paths.iter().map(|p| p.to_string()).collect();
    WorktreePlan { seen, branch: None, paths, message: "Bring it in\n\nWhy".into(), close: true, discard: false, unlock: false }
}

const ALL: [&str; 4] = ["a.txt", "b.txt", "c.txt", "new name.txt"];

fn code(e: CoreError) -> String {
    match e {
        CoreError::Coded { code, .. } => code,
        e => panic!("{e:?}"),
    }
}

/// What a failure or an undo has to bring back: HEAD's branch and commit, the index, the files.
fn snapshot(path: &str) -> [String; 4] {
    let wt = Path::new(path);
    let read = |f: &str| fs::read_to_string(wt.join(f)).unwrap_or_default();
    [
        git_out(wt, &["symbolic-ref", "-q", "HEAD"]),
        git_out(wt, &["rev-parse", "HEAD"]),
        git_out(wt, &["status", "--porcelain"]),
        format!("{}|{}|{}|{}", read("a.txt"), read("b.txt"), read("c.txt"), read("new name.txt")),
    ]
}

#[test]
fn a_worktree_tells_what_is_in_it_and_reading_it_changes_nothing() {
    let (tmp, path, repo) = with_work("wt-state");
    let before = snapshot(&path);
    let s = seen(&repo);
    let names = |files: &[otto_core::FileChange]| files.iter().map(|f| f.path.clone()).collect::<Vec<_>>();
    assert_eq!(names(&s.files), ALL);
    assert_eq!(s.files[3].old_path.as_deref(), Some("old.txt"));
    assert_eq!(names(&s.committed), [".gitignore", "b.txt", "old.txt"]);
    assert_eq!((s.ahead, s.base.as_str(), s.loose, s.busy, s.lock.as_deref()), (1, "main", 0, false, None));
    let mut ignored = s.ignored.clone();
    ignored.sort();
    assert_eq!(ignored, [".env", "build/"]);
    assert!(s.changed > 1_600_000_000);
    let diff = repo.worktree_file_diff(s.clone(), s.files[1].clone(), false).unwrap();
    assert!(diff.hunks[0].lines.iter().any(|l| l.text == "unstaged"));
    assert_eq!(repo.worktree_file_diff(s.clone(), s.committed[1].clone(), true).unwrap().hunks.len(), 1);
    assert_eq!(snapshot(&path), before);
    cleanup(&tmp, &path);
}

#[test]
fn a_worktree_is_brought_in_and_closed_and_undo_brings_it_back() {
    let (tmp, path, repo) = with_work("wt-bring");
    let before = snapshot(&path);
    repo.bring_in_worktree(plan(seen(&repo), &ALL)).unwrap();
    assert!(!Path::new(&path).exists() && repo.worktrees().unwrap().len() == 1);
    assert_eq!(repo.head_name().unwrap(), "main", "the main project stays on its branch");
    assert_eq!(git_out(&tmp, &["log", "-1", "--format=%B", "agent/x"]).trim(), "Bring it in\n\nWhy");
    assert_eq!(git_out(&tmp, &["show", "--name-status", "--format=", "agent/x"]), "M\ta.txt\nM\tb.txt\nA\tc.txt\nR100\told.txt\tnew name.txt\n");
    repo.checkout("agent/x".into(), false).unwrap(); // it is free now
    repo.undo().unwrap();

    assert_eq!(repo.undo().unwrap(), "Bring In and Close Worktree");
    assert_eq!(snapshot(&path), before);

    // Moved on since: undo leaves it alone.
    repo.bring_in_worktree(plan(seen(&repo), &ALL)).unwrap();
    git(&tmp, &["switch", "-q", "agent/x"]);
    commit_file(&tmp, "later.txt", "l", "later");
    git(&tmp, &["switch", "-q", "main"]);
    let tip = git_out(&tmp, &["rev-parse", "agent/x"]);
    assert!(repo.undo().is_err());
    assert_eq!(git_out(&tmp, &["rev-parse", "agent/x"]), tip);
    assert!(!Path::new(&path).exists());
    cleanup(&tmp, &path);
}

#[test]
fn files_left_out_keep_the_worktree_open_unless_they_may_go() {
    let (tmp, path, repo) = with_work("wt-some");
    let before = snapshot(&path);
    assert_eq!(code(repo.bring_in_worktree(plan(seen(&repo), &["a.txt"])).unwrap_err()), "worktree_dirty");
    assert_eq!(code(repo.bring_in_worktree(plan(seen(&repo), &[])).unwrap_err()), "worktree_dirty");
    assert_eq!(snapshot(&path), before);

    // Kept open: only the chosen file is committed, also when others are staged.
    repo.bring_in_worktree(WorktreePlan { close: false, ..plan(seen(&repo), &["b.txt"]) }).unwrap();
    assert_eq!(git_out(&tmp, &["show", "--name-only", "--format=", "agent/x"]), "b.txt\n");
    assert_eq!(seen(&repo).files.len(), 3);
    repo.undo().unwrap();
    assert_eq!(snapshot(&path), before);

    // Thrown away with the folder, and back with it.
    repo.bring_in_worktree(WorktreePlan { discard: true, ..plan(seen(&repo), &["a.txt"]) }).unwrap();
    assert!(!Path::new(&path).exists());
    assert_eq!(git_out(&tmp, &["show", "--name-only", "--format=", "agent/x"]), "a.txt\n");
    repo.undo().unwrap();
    assert_eq!(snapshot(&path), before);
    cleanup(&tmp, &path);
}

#[test]
fn a_detached_worktree_needs_a_branch_for_its_work() {
    let (tmp, path, repo) = with_work("wt-nameless");
    let wt = Path::new(&path);
    git(wt, &["switch", "-q", "--detach"]);
    git(&tmp, &["branch", "-q", "-D", "agent/x"]);
    let before = snapshot(&path);
    let s = seen(&repo);
    assert_eq!(s.loose, 1);
    assert_eq!(code(repo.bring_in_worktree(plan(s.clone(), &ALL)).unwrap_err()), "worktree_nameless");
    // A name that is taken: nothing happens.
    assert!(repo.bring_in_worktree(WorktreePlan { branch: Some("main".into()), ..plan(s.clone(), &ALL) }).is_err());
    assert_eq!(snapshot(&path), before);

    repo.bring_in_worktree(WorktreePlan { branch: Some("rescued".into()), ..plan(s, &ALL) }).unwrap();
    assert_eq!(git_out(&tmp, &["rev-list", "--count", "main..rescued"]).trim(), "2");
    repo.undo().unwrap();
    assert_eq!(snapshot(&path), before);
    assert_eq!(git_out(&tmp, &["branch", "--list", "rescued"]), "");

    // Clean, but its commit is nowhere else.
    git(wt, &["reset", "-q", "--hard"]);
    git(wt, &["clean", "-fdq"]);
    assert_eq!(code(repo.bring_in_worktree(plan(seen(&repo), &[])).unwrap_err()), "worktree_dirty");
    let commit = git_out(wt, &["rev-parse", "HEAD"]);
    repo.bring_in_worktree(WorktreePlan { discard: true, ..plan(seen(&repo), &[]) }).unwrap();
    git(&tmp, &["gc", "-q", "--prune=now"]);
    repo.undo().unwrap();
    assert_eq!(git_out(wt, &["rev-parse", "HEAD"]), commit);
    cleanup(&tmp, &path);
}

#[test]
fn a_commit_that_fails_leaves_the_worktree_as_it_was() {
    let (tmp, path, repo) = with_work("wt-hook");
    let hook = tmp.join(".git/hooks/pre-commit");
    let write = |body: &str| {
        fs::create_dir_all(hook.parent().unwrap()).unwrap();
        fs::write(&hook, format!("#!/bin/sh\n{body}\n")).unwrap();
        #[cfg(unix)]
        fs::set_permissions(&hook, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
    };
    write("echo no tests >&2; exit 1");
    let before = snapshot(&path);
    for branch in [None, Some("other".to_string())] {
        let e = repo.bring_in_worktree(WorktreePlan { branch, ..plan(seen(&repo), &ALL) }).unwrap_err().to_string();
        assert!(e.contains("no tests"), "{e}");
        assert_eq!(snapshot(&path), before);
    }
    assert_eq!(git_out(&tmp, &["branch", "--list", "other"]), "");
    // A hook that writes a file: nobody has seen that, so the worktree isn't closed over it.
    write("echo log > written.txt");
    assert_eq!(code(repo.bring_in_worktree(plan(seen(&repo), &ALL)).unwrap_err()), "worktree_dirty");
    fs::remove_file(Path::new(&path).join("written.txt")).unwrap();
    assert_eq!(snapshot(&path), before);
    assert_eq!(repo.undo_label().as_deref(), Some("Add Worktree agent/x"));
    cleanup(&tmp, &path);
}

#[test]
fn what_changed_since_it_was_shown_is_not_touched() {
    let (tmp, path, repo) = with_work("wt-moved");
    let s = seen(&repo);
    fs::write(Path::new(&path).join("b.txt"), "the agent goes on").unwrap();
    let before = snapshot(&path);
    for discard in [false, true] {
        assert_eq!(code(repo.bring_in_worktree(WorktreePlan { discard, ..plan(s.clone(), &ALL) }).unwrap_err()), "worktree_changed");
    }
    assert_eq!(snapshot(&path), before);

    // In the middle of a merge.
    git(Path::new(&path), &["reset", "-q", "--hard"]);
    git(Path::new(&path), &["clean", "-fdq"]);
    commit_file(&tmp, "z.txt", "z", "on main");
    git(Path::new(&path), &["merge", "-q", "--no-commit", "--no-ff", "main"]);
    let s = seen(&repo);
    assert!(s.busy);
    assert_eq!(code(repo.bring_in_worktree(plan(s, &["z.txt"])).unwrap_err()), "worktree_busy");
    cleanup(&tmp, &path);
}

#[test]
fn a_locked_worktree_closes_only_when_told_to_and_the_open_one_never() {
    let (tmp, path) = with_linked("wt-lock-close");
    git(&tmp, &["worktree", "lock", "--reason", "on a stick", &path]);
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let s = seen(&repo);
    assert_eq!(s.lock.as_deref(), Some("on a stick"));
    assert_eq!(code(repo.bring_in_worktree(plan(s.clone(), &[])).unwrap_err()), "worktree_locked");
    repo.bring_in_worktree(WorktreePlan { unlock: true, ..plan(s, &[]) }).unwrap();
    assert!(!Path::new(&path).exists());
    assert_eq!(repo.undo().unwrap(), "Close Worktree");
    assert_eq!(seen(&repo).lock.as_deref(), Some("on a stick"));

    let own = RepoHandle::open(path.clone()).unwrap();
    assert_eq!(code(own.bring_in_worktree(plan(seen(&own), &[])).unwrap_err()), "worktree_protected");
    // Its folder is gone: not among the states.
    git(&tmp, &["worktree", "unlock", &path]);
    fs::remove_dir_all(&path).unwrap();
    assert!(repo.worktree_states().unwrap().is_empty());
    cleanup(&tmp, &path);
}

#[cfg(unix)]
#[test]
fn an_agent_writes_the_message_for_the_chosen_files_only() {
    let (tmp, path, repo) = with_work("wt-message");
    let agent = fake_agent("wt-message", r#"in=$(cat); case "$in" in *unstaged*) exit 3;; *staged*) echo '{"subject":"Say it","body":"Because"}';; *) exit 4;; esac"#);
    let stop = otto_core::StopSignal::new;
    assert_eq!(repo.suggest_worktree_message(seen(&repo), vec!["a.txt".into()], agent.clone(), stop().into()).unwrap(), "Say it\n\nBecause");
    assert!(repo.suggest_worktree_message(seen(&repo), vec!["b.txt".into()], agent, stop().into()).is_err());
    cleanup(&tmp, &path);
}
