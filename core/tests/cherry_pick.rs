//! Cherry-picking commits somebody else wrote: who is the author afterwards, and what the message says.

mod common;

use std::{fs, path::Path, sync::Arc};

use common::*;
use otto_core::{PickOptions, RepoHandle};

const KEEP: PickOptions = PickOptions { take_over: false, credit: false, note_source: false };
const TAKE: PickOptions = PickOptions { take_over: true, credit: false, note_source: false };

/// Commits `file` as `who`, dated 2001, and returns the id.
fn by(dir: &Path, who: &str, file: &str, content: &str, msg: &str) -> String {
    fs::write(dir.join(file), content).unwrap();
    git(dir, &["add", "--", file]);
    git(dir, &["commit", "-q", "--author", who, "--date", "1000000000 +0300", "-m", msg]);
    git_out(dir, &["rev-parse", "HEAD"]).trim().to_string()
}

const ADA: &str = "Ada <ada@example.com>";

/// Ids go to the pick newest first, as the history hands them over: these commits share a second.
/// On `side`: a commit by Ada, one of mine ("t"), one by Ada again. main has only the base.
fn setup(name: &str) -> (std::path::PathBuf, Arc<RepoHandle>, [String; 3]) {
    let tmp = fresh_repo(name);
    commit_file(&tmp, "a", "1\n", "base");
    git(&tmp, &["switch", "-q", "-c", "side"]);
    let one = by(&tmp, ADA, "b", "b\n", "fix: add b\n\nWhy it is needed.\n---\nnot a divider");
    let mine = by(&tmp, "t <t@t>", "c", "c\n", "add c");
    let two = by(&tmp, ADA, "a", "2\n", "change a\n\nSigned-off-by: Ada <ada@example.com>");
    git(&tmp, &["switch", "-q", "main"]);
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    (tmp, repo, [one, mine, two])
}

/// `Author|committer` of the last `n` commits, newest first.
fn people(dir: &Path, n: &str) -> String {
    git_out(dir, &["log", "--format=%an|%cn", "-n", n])
}

fn message(dir: &Path, rev: &str) -> String {
    git_out(dir, &["show", "-s", "--format=%B", rev]).trim_end().to_string()
}

#[test]
fn only_commits_with_another_name_and_email_are_foreign() {
    let (tmp, repo, [one, mine, _]) = setup("pick-foreign");
    let found = repo.foreign_commits(vec![mine.clone(), one.clone()]).unwrap();
    assert_eq!(found.len(), 1);
    assert_eq!((found[0].id.as_str(), found[0].summary.as_str()), (one.as_str(), "fix: add b"));
    assert_eq!((found[0].author.as_str(), found[0].email.as_str()), ("Ada", "ada@example.com"));
    assert!(repo.foreign_commits(vec![]).unwrap().is_empty());

    // The same person under another email, another name, or both by way of .mailmap.
    git(&tmp, &["switch", "-q", "side"]);
    let web = by(&tmp, "T <1+t@users.noreply.example.com>", "d", "d\n", "web edit");
    let renamed = by(&tmp, "Old Name <T@T>", "d", "d2\n", "old name");
    let mapped = by(&tmp, "Old Name <old@example.com>", "d", "d3\n", "old email");
    assert_eq!(repo.foreign_commits(vec![web.clone(), renamed.clone(), mapped.clone()]).unwrap().len(), 1);
    fs::write(tmp.join(".mailmap"), "t <t@t> <old@example.com>\n").unwrap();
    assert!(repo.foreign_commits(vec![web, renamed, mapped]).unwrap().is_empty());
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn keeping_the_author_can_note_the_original_commit() {
    let (tmp, repo, [one, mine, _]) = setup("pick-keep");
    repo.cherry_pick_with(vec![one.clone()], KEEP).unwrap();
    assert_eq!(people(&tmp, "1"), "Ada|t\n");
    assert_eq!(message(&tmp, "HEAD"), message(&tmp, &one));
    repo.undo().unwrap();

    repo.cherry_pick_with(vec![mine.clone(), one.clone()], PickOptions { note_source: true, ..KEEP }).unwrap();
    assert_eq!(people(&tmp, "2"), "t|t\nAda|t\n");
    assert_eq!(message(&tmp, "HEAD"), format!("add c\n\n(cherry picked from commit {mine})"));
    assert!(message(&tmp, "HEAD^").ends_with(&format!("(cherry picked from commit {one})")));
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn taking_over_changes_only_other_peoples_commits() {
    let (tmp, repo, [one, mine, two]) = setup("pick-take");
    let before = git_out(&tmp, &["rev-parse", "HEAD"]);
    repo.cherry_pick_with(vec![two.clone(), mine.clone(), one.clone()], TAKE).unwrap();
    assert_eq!(people(&tmp, "3"), "t|t\nt|t\nt|t\n");
    assert_eq!(message(&tmp, "HEAD^^"), message(&tmp, &one), "the message is untouched");
    let dates: Vec<i64> = git_out(&tmp, &["log", "--format=%at", "-3"]).lines().map(|l| l.parse().unwrap()).collect();
    assert_eq!(dates[1], 1_000_000_000, "my own commit keeps its date");
    assert!(dates[0] > 1_600_000_000 && dates[2] > 1_600_000_000, "taken over now: {dates:?}");
    assert_eq!(fs::read_to_string(tmp.join("a")).unwrap(), "2\n");
    repo.undo().unwrap();
    assert_eq!(git_out(&tmp, &["rev-parse", "HEAD"]), before);

    // With everything on: credit for Ada only on her commits, the original's id on all of them.
    repo.cherry_pick_with(vec![two.clone(), mine.clone(), one.clone()], PickOptions { take_over: true, credit: true, note_source: true }).unwrap();
    assert_eq!(
        message(&tmp, "HEAD"),
        format!("change a\n\nSigned-off-by: Ada <ada@example.com>\nCo-authored-by: Ada <ada@example.com>\n(cherry picked from commit {two})")
    );
    assert_eq!(message(&tmp, "HEAD^"), format!("add c\n\n(cherry picked from commit {mine})"));
    assert_eq!(git_out(&tmp, &["show", "-s", "--format=%at %ad", "--date=format:%z", "HEAD^"]).trim(), "1000000000 +0300");
    assert_eq!(
        message(&tmp, "HEAD^^"),
        format!("fix: add b\n\nWhy it is needed.\n---\nnot a divider\n\nCo-authored-by: Ada <ada@example.com>\n(cherry picked from commit {one})")
    );

    // Picked again from there: Ada is credited already.
    let credited = by(&tmp, ADA, "e", "e\n", "add e\n\nCo-authored-by: Ada <ada@example.com>\nReviewed-by: Bo <bo@example.com>");
    git(&tmp, &["reset", "-q", "--hard", "HEAD^"]);
    repo.cherry_pick_with(vec![credited], PickOptions { credit: true, ..TAKE }).unwrap();
    assert_eq!(message(&tmp, "HEAD").matches("Co-authored-by").count(), 1);
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn the_choice_survives_a_conflict_and_the_commits_after_it() {
    let (tmp, repo, [_, _, two]) = setup("pick-conflict");
    git(&tmp, &["switch", "-q", "side"]);
    let last = by(&tmp, ADA, "z", "z\n", "add z");
    git(&tmp, &["switch", "-q", "main"]);
    commit_file(&tmp, "a", "ours\n", "ours");
    repo.cherry_pick_with(vec![last, two], PickOptions { credit: true, ..TAKE }).unwrap();
    assert_eq!(repo.operation_state().unwrap().unwrap().conflicted, ["a"]);
    fs::write(tmp.join("a"), "both\n").unwrap();
    repo.mark_resolved("a".into()).unwrap();
    repo.continue_operation().unwrap();
    assert_eq!(repo.operation_state().unwrap(), None);
    assert_eq!(people(&tmp, "2"), "t|t\nt|t\n");
    assert_eq!(message(&tmp, "HEAD"), "add z\n\nCo-authored-by: Ada <ada@example.com>");
    assert!(message(&tmp, "HEAD^").contains("Co-authored-by: Ada <ada@example.com>"));
    fs::remove_dir_all(&tmp).unwrap();
}
