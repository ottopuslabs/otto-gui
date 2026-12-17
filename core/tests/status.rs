//! `status()` rows and their line counts, one situation per test.
mod common;

use std::fs;

use common::{commit_file, fresh_repo, git};
use otto_core::{ChangeKind, ChangeKind::*, ChangeRow, RepoHandle};

type R = (String, ChangeKind, bool, Option<u32>, Option<u32>);

fn rows(tmp: &std::path::Path) -> Vec<R> {
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let rows = repo.status().unwrap();
    rows.into_iter()
        .map(
            |ChangeRow {
                 path,
                 kind,
                 staged,
                 added,
                 removed,
             }| (path, kind, staged, added, removed),
        )
        .collect()
}

fn row(path: &str, kind: ChangeKind, staged: bool, a: Option<u32>, d: Option<u32>) -> R {
    (path.into(), kind, staged, a, d)
}

#[test]
fn staged_and_unstaged_edit_of_one_file_count_separately() {
    let tmp = fresh_repo("st-both");
    commit_file(&tmp, "a.txt", "1\n2\n3\n", "init");
    fs::write(tmp.join("a.txt"), "1\n2\n3\n4\n").unwrap();
    git(&tmp, &["add", "a.txt"]);
    fs::write(tmp.join("a.txt"), "x\n2\n3\n4\n").unwrap();
    assert_eq!(
        rows(&tmp),
        vec![
            row("a.txt", Modified, true, Some(1), Some(0)),
            row("a.txt", Modified, false, Some(1), Some(1))
        ]
    );
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn staged_rename_has_counts_and_unstaged_untracked_has_none() {
    let tmp = fresh_repo("st-rename");
    commit_file(&tmp, "old.txt", "a\nb\nc\nd\n", "init");
    git(&tmp, &["mv", "old.txt", "new.txt"]);
    fs::write(tmp.join("new.txt"), "a\nb\nc\nd\ne\n").unwrap();
    git(&tmp, &["add", "new.txt"]);
    fs::write(tmp.join("loose.txt"), "u\n").unwrap();
    assert_eq!(
        rows(&tmp),
        vec![
            row("new.txt", Renamed, true, Some(1), Some(0)),
            row("loose.txt", Untracked, false, None, None)
        ]
    );
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn binary_files_have_no_counts() {
    let tmp = fresh_repo("st-binary");
    fs::write(tmp.join("b.bin"), [0u8, 1, 2, 3]).unwrap();
    git(&tmp, &["add", "."]);
    git(&tmp, &["commit", "-q", "-m", "init"]);
    fs::write(tmp.join("b.bin"), [0u8, 9, 9, 9, 9]).unwrap();
    assert_eq!(rows(&tmp), vec![row("b.bin", Modified, false, None, None)]);
    git(&tmp, &["add", "b.bin"]);
    assert_eq!(rows(&tmp), vec![row("b.bin", Modified, true, None, None)]);
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn crlf_and_diff_attribute_follow_git() {
    let tmp = fresh_repo("st-attr");
    fs::write(tmp.join(".gitattributes"), "*.dat -diff\n").unwrap();
    fs::write(tmp.join("t.dat"), "a\nb\n").unwrap();
    fs::write(tmp.join("c.txt"), "a\r\nb\r\n").unwrap();
    git(&tmp, &["add", "."]);
    git(&tmp, &["commit", "-q", "-m", "init"]);
    fs::write(tmp.join("t.dat"), "a\nc\n").unwrap();
    fs::write(tmp.join("c.txt"), "a\r\nb\r\nc\r\n").unwrap();
    assert_eq!(
        rows(&tmp),
        vec![
            row("c.txt", Modified, false, Some(1), Some(0)),
            row("t.dat", Modified, false, None, None)
        ]
    );
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn type_change_and_intent_to_add() {
    let tmp = fresh_repo("st-type");
    commit_file(&tmp, "f", "x\n", "init");
    fs::remove_file(tmp.join("f")).unwrap();
    std::os::unix::fs::symlink("elsewhere", tmp.join("f")).unwrap();
    fs::write(tmp.join("n.txt"), "1\n2\n").unwrap();
    git(&tmp, &["add", "-N", "n.txt"]);
    assert_eq!(
        rows(&tmp),
        vec![
            row("f", TypeChange, false, Some(1), Some(1)),
            row("n.txt", Added, false, Some(2), Some(0))
        ]
    );
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn conflicted_file_counts() {
    let tmp = fresh_repo("st-conflict");
    commit_file(&tmp, "f", "a\n", "init");
    git(&tmp, &["switch", "-q", "-c", "x"]);
    commit_file(&tmp, "f", "b\n", "x");
    git(&tmp, &["switch", "-q", "main"]);
    commit_file(&tmp, "f", "c\n", "m");
    let _ = std::process::Command::new("git")
        .args(["merge", "x"])
        .current_dir(&tmp)
        .output();
    let got = rows(&tmp);
    assert_eq!(got.len(), 1);
    assert_eq!((got[0].1, got[0].2), (Conflicted, false));
    assert!(
        got[0].3.is_some() && got[0].4.is_some(),
        "git reports counts for an unmerged path: {got:?}"
    );
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn unborn_head_counts_staged_rows() {
    let tmp = fresh_repo("st-unborn");
    fs::write(tmp.join("a.txt"), "a\n").unwrap();
    git(&tmp, &["add", "a.txt"]);
    fs::write(tmp.join("u.txt"), "u\n").unwrap();
    assert_eq!(
        rows(&tmp),
        vec![
            row("a.txt", Added, true, Some(1), Some(0)),
            row("u.txt", Untracked, false, None, None)
        ]
    );
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn awkward_paths() {
    let tmp = fresh_repo("st-paths");
    let names = [
        "with space.txt",
        "quo\"te.txt",
        "ünï cödé 日本.txt",
        "-dash.txt",
        "[glob]*.txt",
        ":(top)x.txt",
    ];
    for n in names {
        fs::write(tmp.join(n), "1\n").unwrap();
    }
    git(&tmp, &["add", "."]);
    git(&tmp, &["commit", "-q", "-m", "init"]);
    for n in names {
        fs::write(tmp.join(n), "1\n2\n").unwrap();
    }
    let mut want: Vec<_> = names
        .iter()
        .map(|n| row(n, Modified, false, Some(1), Some(0)))
        .collect();
    want.sort_by(|a, b| a.0.cmp(&b.0));
    assert_eq!(rows(&tmp), want);
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn submodule_change() {
    let tmp = fresh_repo("st-sub");
    let sub = fresh_repo("st-sub-inner");
    commit_file(&sub, "s.txt", "s\n", "s1");
    commit_file(&tmp, "a.txt", "a\n", "init");
    git(
        &tmp,
        &[
            "-c",
            "protocol.file.allow=always",
            "submodule",
            "add",
            "-q",
            &sub.display().to_string(),
            "sm",
        ],
    );
    git(&tmp, &["commit", "-q", "-m", "sm"]);
    commit_file(&tmp.join("sm"), "s.txt", "s2\n", "s2");
    assert_eq!(
        rows(&tmp),
        vec![row("sm", Modified, false, Some(1), Some(1))]
    );
    fs::remove_dir_all(&tmp).unwrap();
    fs::remove_dir_all(&sub).unwrap();
}

#[test]
fn deleted_staged_and_many_files() {
    let tmp = fresh_repo("st-many");
    for i in 0..300 {
        fs::write(tmp.join(format!("f{i:03}.txt")), "1\n").unwrap();
    }
    git(&tmp, &["add", "."]);
    git(&tmp, &["commit", "-q", "-m", "init"]);
    git(&tmp, &["rm", "-q", "f000.txt"]);
    for i in 1..300 {
        fs::write(tmp.join(format!("f{i:03}.txt")), "1\n2\n3\n").unwrap();
    }
    let got = rows(&tmp);
    assert_eq!(got[0], row("f000.txt", Deleted, true, Some(0), Some(1)));
    assert_eq!(got.len(), 300);
    assert!(
        got[1..]
            .iter()
            .all(|r| r.1 == Modified && !r.2 && r.3 == Some(2) && r.4 == Some(0))
    );
    fs::remove_dir_all(&tmp).unwrap();
}
