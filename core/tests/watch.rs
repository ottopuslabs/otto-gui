//! Live refresh in the cases the main watch test doesn't reach: linked worktrees and git's own noise.

mod common;

use std::{
    fs,
    path::Path,
    sync::{Arc, Mutex, mpsc},
    time::Duration,
};

use common::*;
use otto_core::{ChangeEvent, RepoHandle, RepoObserver};

struct Tx(Mutex<mpsc::Sender<ChangeEvent>>);
impl RepoObserver for Tx {
    fn on_change(&self, event: ChangeEvent) {
        let _ = self.0.lock().unwrap().send(event);
    }
}

/// Starts watching `repo`, in `dir`, and waits until what happened before is reported, on a busy Mac well
/// after. Events come in order: once a new file's is here and it is quiet, nothing from before is left.
/// What git did just before can be reported together with the file, and then only as Refs: write it again.
fn watched(repo: &RepoHandle, dir: &Path) -> mpsc::Receiver<ChangeEvent> {
    let (tx, rx) = mpsc::channel();
    repo.watch(Arc::new(Tx(Mutex::new(tx)))).unwrap();
    let quiet = || while rx.recv_timeout(Duration::from_millis(500)).is_ok() {};
    let write = || fs::write(dir.join("settled.txt"), format!("{:?}", std::time::Instant::now())).unwrap(); // new each time
    write();
    while rx.recv_timeout(Duration::from_secs(10)).expect("the watcher reports a new file") != ChangeEvent::Worktree {
        quiet();
        write();
    }
    quiet();
    rx
}

fn events(rx: &mpsc::Receiver<ChangeEvent>) -> Vec<ChangeEvent> {
    std::iter::from_fn(|| rx.recv_timeout(Duration::from_secs(2)).ok()).collect()
}

/// One write can come as two events, too far apart on a busy Mac to be reported as one.
fn only_worktree(events: &[ChangeEvent]) -> bool {
    !events.is_empty() && events.iter().all(|e| *e == ChangeEvent::Worktree)
}

#[test]
fn a_window_on_a_linked_worktree_sees_its_own_files_and_commits() {
    let tmp = fresh_repo("watch-linked");
    commit_file(&tmp, "a.txt", "a", "init");
    let linked = tmp.with_extension("linked");
    let _ = fs::remove_dir_all(&linked);
    git(&tmp, &["worktree", "add", "-q", "-b", "agent", linked.to_str().unwrap()]);

    let repo = RepoHandle::open(linked.display().to_string()).unwrap();
    let rx = watched(&repo, &linked);
    fs::write(linked.join("new.txt"), "x").unwrap();
    assert_eq!(rx.recv_timeout(Duration::from_secs(3)), Ok(ChangeEvent::Worktree));
    while rx.try_recv().is_ok() {}

    // This worktree's HEAD and index live in .git/worktrees/<name>, outside its folder.
    git(&linked, &["add", "new.txt"]);
    git(&linked, &["commit", "-q", "-m", "in linked"]);
    assert!(events(&rx).contains(&ChangeEvent::Refs));
    fs::remove_dir_all(&tmp).unwrap();
    fs::remove_dir_all(&linked).unwrap();
}

#[test]
fn a_commit_made_in_another_worktree_refreshes_the_main_window() {
    let tmp = fresh_repo("watch-other");
    commit_file(&tmp, "a.txt", "a", "init");
    let linked = tmp.with_extension("other");
    let _ = fs::remove_dir_all(&linked);
    git(&tmp, &["worktree", "add", "-q", "-b", "agent", linked.to_str().unwrap()]);

    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let rx = watched(&repo, &tmp);
    // Branch refs are shared by all worktrees, so the branch list in this window is now stale.
    commit_file(&linked, "b.txt", "b", "agent work");
    assert!(events(&rx).contains(&ChangeEvent::Refs));
    fs::remove_dir_all(&tmp).unwrap();
    fs::remove_dir_all(&linked).unwrap();
}

/// The list of worktrees is shared too: one that is added, or forgotten after its folder went, shows in every window.
#[test]
fn a_worktree_that_comes_or_goes_refreshes_the_other_windows() {
    let tmp = fresh_repo("watch-list");
    commit_file(&tmp, "a.txt", "a", "init");
    let (linked, other) = (tmp.with_extension("linked"), tmp.with_extension("other"));
    let _ = (fs::remove_dir_all(&linked), fs::remove_dir_all(&other));
    git(&tmp, &["worktree", "add", "-q", "-b", "agent", linked.to_str().unwrap()]);
    let handles = [(RepoHandle::open(tmp.display().to_string()).unwrap(), &tmp), (RepoHandle::open(linked.display().to_string()).unwrap(), &linked)];
    let windows = handles.each_ref().map(|(repo, dir)| watched(repo, dir));

    // Reading what is in them is no change.
    handles[0].0.worktree_states().unwrap();
    for rx in &windows {
        assert_eq!(events(rx), vec![]);
    }

    git(&tmp, &["worktree", "add", "-q", "--detach", other.to_str().unwrap()]);
    for rx in &windows {
        assert!(events(rx).contains(&ChangeEvent::Refs));
    }
    fs::remove_dir_all(&other).unwrap();
    git(&tmp, &["worktree", "remove", other.to_str().unwrap()]);
    for rx in &windows {
        assert!(events(rx).contains(&ChangeEvent::Refs));
    }
    drop(handles);
    fs::remove_dir_all(&tmp).unwrap();
    fs::remove_dir_all(&linked).unwrap();
}

#[test]
fn git_bookkeeping_does_not_cause_refreshes_but_real_changes_in_git_do() {
    let tmp = fresh_repo("watch-noise");
    commit_file(&tmp, "a.txt", "a", "init");
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let rx = watched(&repo, &tmp);

    // Lock files, loose objects and Otto's own undo log change all the time during any operation.
    fs::write(tmp.join(".git/index.lock"), "").unwrap();
    fs::write(tmp.join(".git/refs/heads/main.lock"), "").unwrap();
    fs::create_dir_all(tmp.join(".git/objects/ab")).unwrap();
    fs::write(tmp.join(".git/objects/ab/cdef"), "x").unwrap();
    fs::create_dir_all(tmp.join(".git/otto")).unwrap();
    fs::write(tmp.join(".git/otto/oplog.json"), "[]").unwrap();
    assert_eq!(events(&rx), vec![], "noise must not refresh the UI");

    git(&tmp, &["tag", "v1"]);
    assert!(events(&rx).contains(&ChangeEvent::Refs), "a new tag is a ref change");
    git(&tmp, &["tag", "-d", "v1"]);
    assert!(events(&rx).contains(&ChangeEvent::Refs), "so is a deleted one");
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn deleting_a_tracked_file_and_working_in_a_subfolder_both_report_worktree_changes() {
    let tmp = fresh_repo("watch-files");
    fs::create_dir_all(tmp.join("src/deep")).unwrap();
    commit_file(&tmp, "src/deep/x.rs", "x", "init");
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let rx = watched(&repo, &tmp);

    fs::write(tmp.join("src/deep/x.rs"), "changed").unwrap();
    assert!(only_worktree(&events(&rx)));
    fs::remove_file(tmp.join("src/deep/x.rs")).unwrap();
    assert!(only_worktree(&events(&rx)));

    // Replacing the observer: only the new one hears about later changes.
    let rx2 = watched(&repo, &tmp);
    fs::write(tmp.join("later.txt"), "y").unwrap();
    assert_eq!(rx2.recv_timeout(Duration::from_secs(3)), Ok(ChangeEvent::Worktree));
    assert!(events(&rx).is_empty());
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn staging_is_a_status_change_and_an_older_stash_that_goes_a_full_one() {
    let tmp = fresh_repo("watch-index");
    commit_file(&tmp, "a.txt", "a", "init");
    let linked = tmp.with_extension("staging");
    let _ = fs::remove_dir_all(&linked);
    git(&tmp, &["worktree", "add", "-q", "-b", "agent", linked.to_str().unwrap()]);
    for i in 0..2 {
        fs::write(tmp.join("a.txt"), format!("stash {i}")).unwrap();
        git(&tmp, &["stash", "push", "-q"]);
    }
    fs::write(tmp.join("a.txt"), "b").unwrap();
    fs::write(linked.join("a.txt"), "b").unwrap();
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let rx = watched(&repo, &tmp);

    git(&tmp, &["add", "a.txt"]);
    let got = events(&rx);
    assert!(!got.is_empty() && !got.contains(&ChangeEvent::Refs), "nothing but status can differ, got {got:?}");
    git(&linked, &["add", "a.txt"]);
    assert_eq!(events(&rx), vec![], "what is staged in another worktree isn't shown here");
    git(&tmp, &["stash", "drop", "-q", "stash@{1}"]); // moves no ref
    assert!(events(&rx).contains(&ChangeEvent::Refs));
    fs::remove_dir_all(&tmp).unwrap();
    fs::remove_dir_all(&linked).unwrap();
}
