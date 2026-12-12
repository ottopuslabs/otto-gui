//! Builds a fixture repo with the git CLI and checks RepoHandle::status against it.

use std::{fs, path::Path, process::Command};

use strand_core::{ChangeKind::*, ChangeRow, RepoHandle};

fn git(dir: &Path, args: &[&str]) {
    let ok = Command::new("git")
        .args(["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"])
        .args(args)
        .current_dir(dir)
        .status()
        .unwrap()
        .success();
    assert!(ok, "git {args:?} failed");
}

fn row(path: &str, kind: strand_core::ChangeKind, staged: bool) -> ChangeRow {
    ChangeRow { path: path.into(), kind, staged }
}

#[test]
fn status_reports_staged_unstaged_and_untracked() {
    let tmp = std::env::temp_dir().join(format!("strand-status-{}", std::process::id()));
    let _ = fs::remove_dir_all(&tmp);
    fs::create_dir_all(&tmp).unwrap();
    git(&tmp, &["init", "-q", "-b", "main"]);
    fs::write(tmp.join("a.txt"), "a\n").unwrap();
    fs::write(tmp.join("gone.txt"), "x\n").unwrap();
    git(&tmp, &["add", "."]);
    git(&tmp, &["commit", "-q", "-m", "init"]);

    fs::write(tmp.join("a.txt"), "a2\n").unwrap(); // unstaged modify
    fs::write(tmp.join("new.txt"), "n\n").unwrap();
    git(&tmp, &["add", "new.txt"]); // staged add
    fs::remove_file(tmp.join("gone.txt")).unwrap(); // unstaged delete
    fs::write(tmp.join("loose.txt"), "u\n").unwrap(); // untracked

    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    assert_eq!(repo.head_name().unwrap(), "main");
    assert_eq!(
        repo.status().unwrap(),
        vec![
            row("new.txt", Added, true),
            row("a.txt", Modified, false),
            row("gone.txt", Deleted, false),
            row("loose.txt", Untracked, false),
        ]
    );
    fs::remove_dir_all(&tmp).unwrap();
}
