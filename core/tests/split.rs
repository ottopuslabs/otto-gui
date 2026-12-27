//! Sorting the uncommitted changes into commits, with a fake agent.
#![cfg(unix)]

mod common;

use std::{fs, os::unix::fs::PermissionsExt, path::{Path, PathBuf}, sync::Arc};

use common::*;
use otto_core::{AgentKind, ChangeKind, CoreError, RepoHandle, SplitCommit, SplitPlan, SplitProblem};

fn agent(tmp: &Path, name: &str, json: &str) -> AgentKind {
    fake_agent(name, &format!("cat >> '{}'\ncat <<'JSON'\n{json}\nJSON", tmp.with_extension("sent").display()))
}

fn sent(tmp: &Path) -> String {
    let file = tmp.with_extension("sent");
    let text = fs::read_to_string(&file).unwrap_or_default();
    let _ = fs::remove_file(file);
    text
}

fn numbered(change: &[(usize, &str)]) -> String {
    (1..=60).map(|n| change.iter().find(|(at, _)| *at == n).map_or(format!("line {n}\n"), |(_, text)| text.to_string())).collect()
}

/// Pieces, in the order of the diff: 1 and 2 are hunks of a.txt, 3 b.txt (deleted), 4 new.txt, 5 old.txt → renamed.txt.
fn changed(name: &str) -> (PathBuf, Arc<RepoHandle>) {
    let tmp = fresh_repo(name);
    fs::write(tmp.join("a.txt"), numbered(&[])).unwrap();
    fs::write(tmp.join("old.txt"), "same\nas\nbefore\n").unwrap();
    commit_file(&tmp, "b.txt", "b\n", "seed");
    git(&tmp, &["add", "-A"]);
    git(&tmp, &["commit", "-q", "-m", "feat: init"]);
    fs::write(tmp.join("a.txt"), numbered(&[(5, "five\nand a half\n"), (50, "fifty\n")])).unwrap();
    fs::remove_file(tmp.join("b.txt")).unwrap();
    fs::write(tmp.join("new.txt"), "fresh\n").unwrap();
    git(&tmp, &["mv", "old.txt", "renamed.txt"]);
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    (tmp, repo)
}

const TWO: &str = r#"{"commits":[{"subject":"fix: fifty","body":"why","pieces":[2,3]},{"subject":"feat: five","body":"","pieces":[5,1,4]}]}"#;

fn plan(tmp: &Path, repo: &RepoHandle, name: &str) -> SplitPlan {
    repo.suggest_split(agent(tmp, name, TWO), Default::default()).unwrap()
}

fn show(tmp: &Path, what: &str) -> String {
    git_out(tmp, &["show", what])
}

#[test]
fn hunks_of_one_file_go_into_different_commits_and_one_undo_takes_all_back() {
    let (tmp, repo) = changed("split-two");
    let (status, head) = (git_out(&tmp, &["status", "--porcelain"]), git_out(&tmp, &["rev-parse", "HEAD"]));
    let plan = plan(&tmp, &repo, "split-two");
    let pieces: Vec<_> = plan.pieces.iter().map(|p| (p.id, p.path.as_str(), p.kind, p.partial, p.added, p.removed)).collect();
    assert_eq!(pieces, [
        (1, "a.txt", ChangeKind::Modified, true, 2, 1),
        (2, "a.txt", ChangeKind::Modified, true, 1, 1),
        (3, "b.txt", ChangeKind::Deleted, false, 0, 1),
        (4, "new.txt", ChangeKind::Added, false, 1, 0),
        (5, "renamed.txt", ChangeKind::Renamed, false, 0, 0),
    ]);
    assert_eq!(plan.commits, [
        SplitCommit { message: "fix: fifty\n\nwhy".into(), pieces: vec![2, 3] },
        SplitCommit { message: "feat: five".into(), pieces: vec![1, 4, 5] },
    ]);
    let request = sent(&tmp);
    for wanted in ["feat: init\nseed", "### Piece 2: `a.txt` (part of the file's changes, +1 -1)", "+fifty\n", "renamed from `old.txt`", "+fresh\n"] {
        assert!(request.contains(wanted), "{wanted:?} is not in:\n{request}");
    }
    assert_eq!(git_out(&tmp, &["status", "--porcelain"]), status, "asking changes nothing");
    assert_eq!(repo.undo_label(), None);

    let done = repo.commit_split(plan, Default::default()).unwrap();
    assert_eq!((done.made, done.problem), (2, None));
    assert_eq!(git_out(&tmp, &["log", "--format=%s%n%b", "-2"]), "feat: five\n\nfix: fifty\nwhy\n\n");
    assert_eq!(show(&tmp, "HEAD~1:a.txt"), numbered(&[(50, "fifty\n")]));
    assert_eq!(git_out(&tmp, &["ls-tree", "--name-only", "HEAD~1"]), "a.txt\nold.txt\n");
    assert_eq!(show(&tmp, "HEAD:a.txt"), numbered(&[(5, "five\nand a half\n"), (50, "fifty\n")]));
    assert_eq!(git_out(&tmp, &["ls-tree", "--name-only", "HEAD"]), "a.txt\nnew.txt\nrenamed.txt\n");
    assert_eq!(git_out(&tmp, &["status", "--porcelain"]), "");

    assert_eq!(repo.undo().unwrap(), "Split into 2 Commits");
    assert_eq!(git_out(&tmp, &["rev-parse", "HEAD"]), head);
    assert_eq!(git_out(&tmp, &["status", "--porcelain"]), status, "also what was staged");
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn the_user_can_change_the_plan_and_leave_changes_out() {
    let (tmp, repo) = changed("split-edited");
    let mut plan = plan(&tmp, &repo, "split-edited");
    plan.commits = vec![SplitCommit { message: "only five".into(), pieces: vec![1] }];
    let mut wrong = plan.clone();
    for (message, pieces) in [(" ", vec![1]), ("m", vec![]), ("m", vec![9]), ("m", vec![1, 1])] {
        wrong.commits = vec![SplitCommit { message: message.into(), pieces }];
        assert!(repo.commit_split(wrong.clone(), Default::default()).is_err());
    }
    assert_eq!(repo.undo_label(), None);
    assert_eq!(repo.commit_split(plan, Default::default()).unwrap().made, 1);
    assert_eq!(show(&tmp, "HEAD:a.txt"), numbered(&[(5, "five\nand a half\n")]));
    assert_eq!(git_out(&tmp, &["status", "--porcelain"]), " M a.txt\n D b.txt\n D old.txt\n?? new.txt\n?? renamed.txt\n");
    assert_eq!(fs::read_to_string(tmp.join("a.txt")).unwrap(), numbered(&[(5, "five\nand a half\n"), (50, "fifty\n")]));
    fs::remove_dir_all(&tmp).unwrap();
}

/// Every passage looks the same, so a hunk is only in the right place by its number.
#[test]
fn a_hunk_in_repeated_text_lands_where_it_was() {
    let tmp = fresh_repo("split-repeated");
    let block = "{\n  a\n  b\n  c\n  d\n  e\n  f\n  g\n}\n";
    commit_file(&tmp, "a.txt", &block.repeat(30), "init");
    let lines = |edits: &[usize]| {
        let mut l: Vec<String> = block.repeat(30).lines().map(String::from).collect();
        for &e in edits.iter().rev() {
            l[e * 9 + 4] = "  D".into();
            for _ in 0..9 { l.insert(e * 9 + 4, "  new".into()) }
        }
        l.join("\n") + "\n"
    };
    fs::write(tmp.join("a.txt"), lines(&[2, 9, 17, 25])).unwrap();
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let json = r#"{"commits":[{"subject":"1","body":"","pieces":[4]},{"subject":"2","body":"","pieces":[2]},{"subject":"3","body":"","pieces":[1,3]}]}"#;
    let plan = repo.suggest_split(agent(&tmp, "split-repeated", json), Default::default()).unwrap();
    assert_eq!(repo.commit_split(plan, Default::default()).unwrap().made, 3);
    assert_eq!(show(&tmp, "HEAD~2:a.txt"), lines(&[25]));
    assert_eq!(show(&tmp, "HEAD~1:a.txt"), lines(&[9, 25]));
    assert_eq!(show(&tmp, "HEAD:a.txt"), lines(&[2, 9, 17, 25]));
    fs::remove_dir_all(&tmp).unwrap();
}

/// No newline at the end, CRLF, an odd name, an executable, a binary, text that isn't UTF-8 and lines taken out only.
#[test]
fn awkward_files_are_committed_byte_for_byte() {
    let tmp = fresh_repo("split-awkward");
    let text = numbered(&[]);
    let crlf = text.replace('\n', "\r\n");
    for name in ["crlf.txt", "çay \"q\".txt", "latin.txt", "run.sh", "cut.txt", "end.txt"] {
        fs::write(tmp.join(name), if name == "crlf.txt" { &crlf } else { &text }).unwrap();
    }
    fs::write(tmp.join("bin"), [0, 1, 2]).unwrap();
    git(&tmp, &["add", "-A"]);
    git(&tmp, &["commit", "-q", "-m", "init"]);
    let edited = numbered(&[(5, "x\n"), (50, "y\n")]);
    fs::write(tmp.join("crlf.txt"), edited.replace('\n', "\r\n")).unwrap();
    fs::write(tmp.join("çay \"q\".txt"), &edited).unwrap();
    fs::write(tmp.join("latin.txt"), [edited.as_bytes(), b"\xe7ay\n"].concat()).unwrap();
    fs::write(tmp.join("run.sh"), &edited).unwrap();
    fs::set_permissions(tmp.join("run.sh"), fs::Permissions::from_mode(0o755)).unwrap();
    fs::write(tmp.join("cut.txt"), numbered(&[(1, ""), (2, ""), (30, ""), (60, "")])).unwrap();
    fs::write(tmp.join("end.txt"), edited.trim_end()).unwrap();
    fs::write(tmp.join("bin"), [0, 9]).unwrap();
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    // One commit per piece, the last piece first.
    let first = repo.suggest_split(agent(&tmp, "split-awkward", r#"{"commits":[]}"#), Default::default()).unwrap_err().to_string();
    assert!(first.contains("piece 1 is missing"), "{first}");
    let count = sent(&tmp).split("Sort the uncommitted changes").nth(1).unwrap().matches("\n### Piece").count();
    let commits: Vec<_> = (1..=count).rev().map(|i| format!(r#"{{"subject":"{i}","body":"","pieces":[{i}]}}"#)).collect();
    let plan = repo.suggest_split(agent(&tmp, "split-awkward", &format!(r#"{{"commits":[{}]}}"#, commits.join(","))), Default::default()).unwrap();
    let partial = |name: &str| plan.pieces.iter().filter(|p| p.path == name && p.partial).count();
    assert_eq!((partial("crlf.txt"), partial("cut.txt"), partial("latin.txt"), partial("run.sh")), (2, 3, 0, 0));
    let tree = plan.tree.clone();
    assert_eq!(repo.commit_split(plan, Default::default()).unwrap().made as usize, count);
    assert_eq!(git_out(&tmp, &["rev-parse", "HEAD^{tree}"]).trim(), tree);
    assert_eq!(git_out(&tmp, &["status", "--porcelain"]), "");
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn private_files_are_neither_sent_nor_committed() {
    let (tmp, repo) = changed("split-private");
    fs::write(tmp.join(".env"), "TOKEN=hunter2\n").unwrap();
    git(&tmp, &["config", "otto.ai", "false"]);
    let ask = || repo.suggest_split(agent(&tmp, "split-private", TWO), Default::default());
    assert!(ask().unwrap_err().to_string().contains("turned off"));
    assert_eq!(sent(&tmp), "");
    git(&tmp, &["config", "--unset", "otto.ai"]);
    let plan = ask().unwrap();
    assert_eq!(plan.withheld, [".env"]);
    assert!(!sent(&tmp).contains("hunter2"));
    assert_eq!(repo.commit_split(plan, Default::default()).unwrap().made, 2);
    assert_eq!(git_out(&tmp, &["status", "--porcelain"]), "?? .env\n");
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn an_agent_gets_one_more_try_and_a_bad_answer_is_reported() {
    let (tmp, repo) = changed("split-retry");
    let good = fake_agent("split-retry", &format!("if grep -q 'piece 5 is missing'; then echo '{TWO}'; else echo '{{\"commits\":[{{\"subject\":\"s\",\"body\":\"\",\"pieces\":[1,2,3,4]}}]}}'; fi"));
    assert_eq!(repo.suggest_split(good, Default::default()).unwrap().commits.len(), 2);
    let bad = agent(&tmp, "split-bad", r#"{"commits":[{"subject":"s","body":"","pieces":[1,2,3,4,5,6]}]}"#);
    let e = repo.suggest_split(bad, Default::default()).unwrap_err();
    assert!(matches!(&e, CoreError::Coded { code, .. } if code == "proposal_unusable") && e.to_string().contains("no piece 6"), "{e}");
    sent(&tmp);
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn changes_made_since_are_noticed() {
    let (tmp, repo) = changed("split-stale");
    let plan = plan(&tmp, &repo, "split-stale");
    fs::write(tmp.join("new.txt"), "newer\n").unwrap();
    let e = repo.commit_split(plan.clone(), Default::default()).unwrap_err();
    assert!(matches!(&e, CoreError::Coded { code, .. } if code == "split_stale"), "{e}");
    fs::write(tmp.join("new.txt"), "fresh\n").unwrap();
    git(&tmp, &["commit", "-q", "--allow-empty", "-m", "elsewhere"]);
    assert!(repo.commit_split(plan, Default::default()).is_err());
    fs::remove_dir_all(&tmp).unwrap();
}

fn hook(tmp: &Path, name: &str, body: &str) {
    let path = tmp.join(".git/hooks").join(name);
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).unwrap();
}

#[test]
fn a_hook_that_refuses_ends_the_series_there() {
    let (tmp, repo) = changed("split-hook");
    let (status, head) = (git_out(&tmp, &["status", "--porcelain"]), git_out(&tmp, &["rev-parse", "HEAD"]));
    let plan = plan(&tmp, &repo, "split-hook");
    hook(&tmp, "commit-msg", "if grep -q five \"$1\"; then echo 'no fives' >&2; exit 1; fi");
    let done = repo.commit_split(plan.clone(), Default::default()).unwrap();
    assert_eq!(done.made, 1);
    assert!(matches!(&done.problem, Some(SplitProblem::Refused { msg }) if msg.contains("no fives")), "{done:?}");
    assert_eq!(git_out(&tmp, &["status", "--porcelain"]), " M a.txt\n D old.txt\n?? new.txt\n?? renamed.txt\n");
    repo.undo().unwrap();
    assert_eq!((git_out(&tmp, &["status", "--porcelain"]), git_out(&tmp, &["rev-parse", "HEAD"])), (status.clone(), head.clone()));

    // Refused at once: as if nothing had happened.
    hook(&tmp, "commit-msg", "echo never >&2; exit 1");
    assert!(repo.commit_split(plan.clone(), Default::default()).unwrap_err().to_string().contains("never"));
    assert_eq!((git_out(&tmp, &["status", "--porcelain"]), repo.undo_label()), (status.clone(), None));

    // A hook that formats what is committed: the next tree would take that back.
    fs::remove_file(tmp.join(".git/hooks/commit-msg")).unwrap();
    hook(&tmp, "pre-commit", "echo formatted > made-by-hook.txt; git add made-by-hook.txt");
    let done = repo.commit_split(plan, Default::default()).unwrap();
    assert_eq!((done.made, done.problem), (1, Some(SplitProblem::HookChanged)));
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn works_before_the_first_commit_and_not_during_a_merge() {
    let tmp = fresh_repo("split-unborn");
    fs::write(tmp.join("a.txt"), "a\n").unwrap();
    fs::write(tmp.join("b.txt"), "b\n").unwrap();
    git(&tmp, &["add", "a.txt"]);
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let json = r#"{"commits":[{"subject":"b","body":"","pieces":[2]},{"subject":"a","body":"","pieces":[1]}]}"#;
    let ask = || repo.suggest_split(agent(&tmp, "split-unborn", json), Default::default());
    let plan = ask().unwrap();
    assert_eq!(repo.commit_split(plan.clone(), Default::default()).unwrap().made, 2);
    assert_eq!(git_out(&tmp, &["log", "--format=%s"]), "a\nb\n");
    repo.undo().unwrap();
    assert_eq!(git_out(&tmp, &["status", "--porcelain"]), "A  a.txt\n?? b.txt\n");

    repo.commit_split(plan, Default::default()).unwrap();
    let e = ask().unwrap_err();
    assert!(matches!(&e, CoreError::Coded { code, .. } if code == "nothing_to_split"), "{e}");
    git(&tmp, &["switch", "-q", "-c", "other", "HEAD~1"]);
    commit_file(&tmp, "c.txt", "c\n", "c");
    git(&tmp, &["merge", "-q", "--no-commit", "main"]);
    let e = ask().unwrap_err();
    assert!(matches!(&e, CoreError::Coded { code, .. } if code == "finish_first"), "{e}");
    sent(&tmp);
    fs::remove_dir_all(&tmp).unwrap();
}
