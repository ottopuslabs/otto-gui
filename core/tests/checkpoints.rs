//! What changed since a checkpoint, in the working tree and in commits made meanwhile.

mod common;

use std::{
    fs,
    process::Command,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use common::{commit_file, fresh_repo, git, git_out};
use otto_core::{ChangeKind, CheckpointChanges, RepoHandle};

fn paths(c: &CheckpointChanges) -> Vec<(&str, ChangeKind)> {
    c.files.iter().map(|f| (f.path.as_str(), f.kind)).collect()
}

#[test]
fn compares_everything_since_the_checkpoint() {
    let tmp = fresh_repo("cp-compare");
    fs::write(tmp.join(".gitignore"), "*.log\n").unwrap();
    let long: String = (0..40).map(|i| format!("line {i}\n")).collect();
    fs::write(tmp.join("moved.txt"), &long).unwrap();
    fs::write(tmp.join("gone.txt"), "bye\n").unwrap();
    commit_file(&tmp, "a.txt", "one\n", "init");
    git(&tmp, &["add", "."]);
    git(&tmp, &["commit", "-q", "-m", "more"]);
    // Uncommitted before the checkpoint: part of it, so not a change since.
    fs::write(tmp.join("a.txt"), "one\nmine\n").unwrap();
    fs::write(tmp.join("mine.txt"), "mine\n").unwrap();
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let cp = repo.create_checkpoint("before the agent".into()).unwrap();
    assert!(!cp.automatic);

    let same = repo.checkpoint_changes(cp.id.clone()).unwrap();
    assert!(same.files.is_empty(), "{:?}", same.files);
    assert_eq!((same.commits, same.taken_on), (0, None));

    // The agent commits some of its work, stages some, and leaves the rest.
    commit_file(&tmp, "committed.txt", "c\n", "agent's commit");
    fs::write(tmp.join("a.txt"), "one\nmine\nagent\n").unwrap();
    git(&tmp, &["add", "a.txt"]);
    fs::write(tmp.join("new [1].txt"), "n\n").unwrap();
    fs::write(tmp.join("noise.log"), "ignored\n").unwrap();
    fs::remove_file(tmp.join("gone.txt")).unwrap();
    fs::rename(tmp.join("moved.txt"), tmp.join("renamed.txt")).unwrap();

    let status = git_out(&tmp, &["status", "--porcelain"]);
    let refs = git_out(&tmp, &["for-each-ref"]);
    let c = repo.checkpoint_changes(cp.id.clone()).unwrap();
    assert_eq!(
        paths(&c),
        [
            ("a.txt", ChangeKind::Modified),
            ("committed.txt", ChangeKind::Added),
            ("gone.txt", ChangeKind::Deleted),
            ("new [1].txt", ChangeKind::Added),
            ("renamed.txt", ChangeKind::Renamed),
        ]
    );
    assert_eq!((c.files[0].added, c.files[0].removed), (Some(1), Some(0)));
    assert_eq!(c.commits, 1);
    assert_eq!(git_out(&tmp, &["status", "--porcelain"]), status, "the index and files are untouched");
    assert_eq!(git_out(&tmp, &["for-each-ref"]), refs, "looking adds no checkpoint");
    let left: Vec<_> = fs::read_dir(tmp.join(".git/otto")).unwrap().flatten().map(|f| f.file_name()).collect();
    assert!(left.iter().all(|f| !f.to_string_lossy().contains("index")), "temporary indexes are removed: {left:?}");

    // Each diff goes from the checkpoint to now, and stays that of the list it belongs to.
    fs::write(tmp.join("a.txt"), "changed again\n").unwrap();
    let text = |file: usize| {
        let d = repo.checkpoint_file_diff(cp.id.clone(), c.tree.clone(), c.files[file].clone()).unwrap();
        d.hunks.iter().flat_map(|h| h.lines.iter().map(|l| format!("{:?} {}", l.kind, l.text))).collect::<Vec<_>>()
    };
    assert!(text(0).iter().any(|l| l.contains("agent")) && !text(0).iter().any(|l| l.contains("changed again")), "{:?}", text(0));
    assert_eq!(text(3).len(), 1, "a file with [ ] in its name");
    assert!(text(4).is_empty(), "renamed only");
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn another_branch_is_named_instead_of_counting_its_commits() {
    let tmp = fresh_repo("cp-branch");
    commit_file(&tmp, "a.txt", "one\n", "init");
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let cp = repo.create_checkpoint("cp".into()).unwrap();
    git(&tmp, &["switch", "-q", "-c", "feature/x"]);
    commit_file(&tmp, "b.txt", "two\n", "on feature");
    let c = repo.checkpoint_changes(cp.id.clone()).unwrap();
    assert_eq!((c.commits, c.taken_on.as_deref()), (0, Some("main")));
    assert_eq!(paths(&c), [("b.txt", ChangeKind::Added)]);
    git(&tmp, &["switch", "-q", "main"]);
    assert_eq!(repo.checkpoint_changes(cp.id).unwrap().taken_on, None);
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn works_before_the_first_commit() {
    let tmp = fresh_repo("cp-unborn");
    fs::write(tmp.join("a.txt"), "one\n").unwrap();
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let cp = repo.create_checkpoint("cp".into()).unwrap();
    fs::write(tmp.join("b.txt"), "two\n").unwrap();
    let c = repo.checkpoint_changes(cp.id.clone()).unwrap();
    assert_eq!((paths(&c), c.commits), (vec![("b.txt", ChangeKind::Added)], 0));
    git(&tmp, &["add", "."]);
    git(&tmp, &["commit", "-q", "-m", "first"]);
    assert_eq!(repo.checkpoint_changes(cp.id).unwrap().commits, 1);
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn ottos_own_checkpoints_are_told_apart() {
    let tmp = fresh_repo("cp-automatic");
    commit_file(&tmp, "a.txt", "one\n", "init");
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let mine = repo.create_checkpoint("mine".into()).unwrap();
    fs::write(tmp.join("a.txt"), "two\n").unwrap();
    repo.restore_checkpoint(mine.id, vec![]).unwrap();
    let list: Vec<_> = repo.checkpoints().unwrap().into_iter().map(|c| (c.label, c.automatic)).collect();
    assert_eq!(list, [("Before restoring checkpoint".to_string(), true), ("mine".to_string(), false)]);
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn restoring_deletes_only_the_new_files_it_was_given() {
    let tmp = fresh_repo("cp-delete");
    fs::write(tmp.join(".gitignore"), "secret\n").unwrap();
    git(&tmp, &["add", "."]);
    commit_file(&tmp, "a.txt", "one\n", "init");
    let write = |path: &str, text: &str| {
        fs::create_dir_all(tmp.join(path).parent().unwrap()).unwrap();
        fs::write(tmp.join(path), text).unwrap();
    };
    write("mine.txt", "mine\n"); // untracked before the checkpoint
    write("Case.txt", "mine\n");
    write("secret", "key\n"); // ignored then
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let cp = repo.create_checkpoint("cp".into()).unwrap();

    write(".gitignore", "");
    write("mine.txt", "agent\n");
    write("new/deep/ö [1].txt", "agent\n");
    write("kept.txt", "agent\n");
    write("staged.txt", "agent\n");
    git(&tmp, &["add", "staged.txt"]);
    fs::rename(tmp.join("Case.txt"), tmp.join("case.txt")).unwrap();
    let c = repo.checkpoint_changes(cp.id.clone()).unwrap();
    assert_eq!(c.untracked, ["kept.txt", "new/deep/ö [1].txt", "secret"]);

    // Everything but kept.txt, and names that aren't new are not taken at their word.
    let read = |path: &str| fs::read_to_string(tmp.join(path)).ok();
    write("later.txt", "after the question\n");
    let ask = ["new/deep/ö [1].txt", "secret", "mine.txt", "a.txt", "../outside"].map(String::from).to_vec();
    repo.restore_checkpoint(cp.id.clone(), ask).unwrap();
    assert!(!tmp.join("new").exists(), "the file and its empty folders are gone");
    assert_eq!(read("mine.txt").as_deref(), Some("mine\n"));
    assert_eq!(read("a.txt").as_deref(), Some("one\n"));
    assert_eq!(read("secret").as_deref(), Some("key\n"), "ignored when the checkpoint was taken");
    assert!(read("kept.txt").is_some() && read("later.txt").is_some());
    assert!(read("Case.txt").is_some());
    assert!(read("staged.txt").is_none(), "git tracks it, so the restore itself removes it");

    repo.undo().unwrap();
    assert_eq!(read("new/deep/ö [1].txt").as_deref(), Some("agent\n"));
    assert_eq!(read("mine.txt").as_deref(), Some("agent\n"));
    assert!(read("staged.txt").is_some());
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn deleting_checkpoints_can_be_undone() {
    let tmp = fresh_repo("cp-remove");
    commit_file(&tmp, "a.txt", "one\n", "init");
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let ids: Vec<_> = ["1", "2", "3"].map(|l| repo.create_checkpoint(l.into()).unwrap().id).to_vec();
    let labels = || repo.checkpoints().unwrap().into_iter().map(|c| c.label).collect::<Vec<_>>();
    repo.delete_checkpoints(vec![ids[0].clone(), ids[2].clone()]).unwrap();
    assert_eq!(labels(), ["2"]);
    assert!(repo.delete_checkpoints(vec![ids[0].clone()]).is_err(), "gone already");
    // Also after the branch has moved.
    commit_file(&tmp, "a.txt", "two\n", "more");
    assert_eq!(repo.undo().unwrap(), "Delete Checkpoints");
    assert_eq!(labels(), ["3", "2", "1"]);
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn only_ottos_own_checkpoints_are_cleaned_up() {
    let tmp = fresh_repo("cp-prune");
    commit_file(&tmp, "a.txt", "one\n", "init");
    // One ref per age in days, as snapshot() names them.
    let take = |label: &str, days: u64| {
        let at = SystemTime::now().duration_since(UNIX_EPOCH).unwrap() - Duration::from_secs(days * 24 * 60 * 60);
        let out = Command::new("git")
            .args(["-c", "user.name=Otto", "-c", "user.email=otto@localhost", "commit-tree", "HEAD^{tree}", "-m", label])
            .env("GIT_COMMITTER_DATE", format!("@{} +0000", at.as_secs()))
            .current_dir(&tmp)
            .output()
            .unwrap();
        assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
        let id = String::from_utf8(out.stdout).unwrap();
        git(&tmp, &["update-ref", &format!("refs/otto/checkpoints/{}", at.as_nanos()), id.trim()]);
    };
    take("Before discarding", 31);
    take("mine, old", 400);
    for _ in 0..55 {
        take("mine", 2);
    }
    take("Before discarding", 29);
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    repo.create_checkpoint("now".into()).unwrap();
    let list = repo.checkpoints().unwrap();
    assert_eq!(list.iter().filter(|c| c.automatic).count(), 1, "the one of 31 days is gone");
    assert_eq!(list.iter().filter(|c| !c.automatic).count(), 57, "the user's own all stay");

    for _ in 0..52 {
        take("Before discarding", 1);
    }
    repo.create_checkpoint("again".into()).unwrap();
    assert_eq!(repo.checkpoints().unwrap().iter().filter(|c| c.automatic).count(), 50);
    fs::remove_dir_all(&tmp).unwrap();
}
