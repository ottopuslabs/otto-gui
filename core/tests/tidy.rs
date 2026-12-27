//! Tidying up a run of commits, with a fake agent.
#![cfg(unix)]

mod common;

use std::{fs, path::{Path, PathBuf}, sync::Arc};

use common::*;
use otto_core::{AgentKind, CoreError, RepoHandle, TidyGroup, TidyMode, TidyPlan};

fn agent(tmp: &Path, name: &str, json: &str) -> AgentKind {
    fake_agent(name, &format!("cat >> '{}'\ncat <<'JSON'\n{json}\nJSON", tmp.with_extension("sent").display()))
}

fn sent(tmp: &Path) -> String {
    let file = tmp.with_extension("sent");
    let text = fs::read_to_string(&file).unwrap_or_default();
    let _ = fs::remove_file(file);
    text
}

fn ids(tmp: &Path, range: &str) -> Vec<String> {
    git_out(tmp, &["rev-list", range]).lines().map(String::from).collect()
}

fn subjects(tmp: &Path) -> String {
    git_out(tmp, &["log", "--format=%s"]).trim().replace('\n', ", ")
}

fn is(e: &CoreError, wanted: &str) -> bool {
    matches!(e, CoreError::Coded { code, .. } if code == wanted)
}

/// init, feat: login, fix, fix2, docs; with a staged, an unstaged and an untracked change.
fn messy(name: &str) -> (PathBuf, Arc<RepoHandle>) {
    let tmp = fresh_repo(name);
    commit_file(&tmp, "other.txt", "o\n", "init");
    commit_file(&tmp, "a.txt", "one\n", "feat: login");
    commit_file(&tmp, "a.txt", "one\ntwo\n", "fix");
    commit_file(&tmp, "a.txt", "one\nthree\n", "fix2");
    commit_file(&tmp, "docs.txt", "d\n", "docs");
    fs::write(tmp.join("docs.txt"), "staged\n").unwrap();
    git(&tmp, &["add", "docs.txt"]);
    fs::write(tmp.join("a.txt"), "unstaged\n").unwrap();
    fs::write(tmp.join("new.txt"), "new\n").unwrap();
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    (tmp, repo)
}

const JOIN: &str = r#"{"groups":[{"subject":"feat: login with three","body":"why","commits":[1,2,3]}]}"#;

fn plan(tmp: &Path, repo: &RepoHandle, name: &str) -> TidyPlan {
    repo.suggest_tidy(ids(tmp, "HEAD~4..HEAD~1"), TidyMode::Join, agent(tmp, name, JOIN), Default::default()).unwrap()
}

#[test]
fn a_run_becomes_one_commit_and_undo_brings_it_back() {
    let (tmp, repo) = messy("tidy-join");
    let state = |t: &Path| (git_out(t, &["status", "--porcelain"]), git_out(t, &["diff", "--cached"]));
    let (before, head, tree) = (state(&tmp), git_out(&tmp, &["rev-parse", "HEAD"]), git_out(&tmp, &["rev-parse", "HEAD^{tree}"]));
    let hint = repo.tidy_hint().unwrap().unwrap();
    let mut oldest_first = ids(&tmp, "HEAD~4..HEAD~1");
    oldest_first.reverse();
    assert_eq!((hint.ids, hint.key), (oldest_first.clone(), oldest_first[1].clone()));

    let plan = plan(&tmp, &repo, "tidy-join");
    assert_eq!(plan.commits.iter().map(|c| (c.message.as_str(), c.pushed)).collect::<Vec<_>>(), [("feat: login", false), ("fix", false), ("fix2", false)]);
    assert_eq!(plan.groups, [TidyGroup { message: "feat: login with three\n\nwhy".into(), commits: oldest_first }]);
    assert_eq!(plan.shared_branch.as_deref(), Some("main"));
    let request = sent(&tmp);
    for wanted in ["before them:\ninit\n", "### Commit 3\nfix2\nFiles:\n  a.txt +1 -1\n", "+three\n"] {
        assert!(request.contains(wanted), "{wanted:?} is not in:\n{request}");
    }
    assert!(!request.contains("unstaged") && !request.contains("+two"), "only the commits, and only their result");

    repo.apply_tidy(plan.clone(), false).unwrap();
    assert_eq!(subjects(&tmp), "docs, feat: login with three, init");
    assert_eq!(git_out(&tmp, &["rev-parse", "HEAD^{tree}"]), tree);
    assert_eq!(git_out(&tmp, &["show", "HEAD~1:a.txt"]), "one\nthree\n");
    assert_eq!(state(&tmp), before);
    assert_eq!(git_out(&tmp, &["symbolic-ref", "HEAD"]), "refs/heads/main\n");
    assert!(is(&repo.apply_tidy(plan, false).unwrap_err(), "tidy_stale"));
    assert_eq!(repo.undo().unwrap(), "Tidy Up Commits");
    assert_eq!((git_out(&tmp, &["rev-parse", "HEAD"]), state(&tmp)), (head, before));
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn the_plan_can_be_changed_but_loses_no_commit() {
    let (tmp, repo) = messy("tidy-edited");
    let mut plan = plan(&tmp, &repo, "tidy-edited");
    let c: Vec<String> = plan.commits.iter().map(|c| c.id.clone()).collect();
    let group = |message: &str, ids: &[&String]| TidyGroup { message: message.into(), commits: ids.iter().map(|i| i.to_string()).collect() };
    for wrong in [vec![group("m", &[&c[0], &c[2]])], vec![group("m", &[&c[1], &c[0], &c[2]])], vec![group("m", &[&c[0], &c[1], &c[2]]), group("m", &[])], vec![], vec![group(" ", &[&c[0], &c[1], &c[2]])]] {
        plan.groups = wrong;
        assert!(repo.apply_tidy(plan.clone(), true).is_err());
    }
    plan.groups = vec![group("feat: login", &[&c[0]]), group("fix", &[&c[1]]), group("fix2", &[&c[2]])];
    assert!(is(&repo.apply_tidy(plan.clone(), true).unwrap_err(), "tidy_nothing"));
    assert_eq!(repo.undo_label(), None);
    plan.groups = vec![group("feat: login", &[&c[0]]), group("fix: three", &[&c[1], &c[2]])];
    repo.apply_tidy(plan, false).unwrap();
    assert_eq!(subjects(&tmp), "docs, fix: three, feat: login, init");
    assert_eq!(ids(&tmp, "HEAD~2")[0], c[0], "what stays the same keeps its id");
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn only_the_message_of_the_last_one_changes() {
    let (tmp, repo) = messy("tidy-message");
    let agent = agent(&tmp, "tidy-message", r#"{"subject":"fix: the login","body":""}"#);
    let plan = repo.suggest_tidy(ids(&tmp, "HEAD~4..HEAD~1"), TidyMode::MessageOnly, agent, Default::default()).unwrap();
    repo.apply_tidy(plan, false).unwrap();
    assert_eq!(subjects(&tmp), "docs, fix: the login, fix, feat: login, init");
    sent(&tmp);
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn authors_dates_and_merges_above_survive() {
    let tmp = fresh_repo("tidy-authors");
    commit_file(&tmp, "a.txt", "1\n", "init");
    let by = |who: &str, file: &str, text: &str, msg: &str| {
        fs::write(tmp.join(file), text).unwrap();
        git(&tmp, &["add", file]);
        git(&tmp, &["commit", "-q", "-m", msg, &format!("--author={who} <{who}@x>"), "--date=2020-01-02T03:04:05+0300"]);
    };
    by("ann", "a.txt", "2\n", "fix");
    by("bob", "a.txt", "3\n", "fix2\n\nCo-authored-by: Cem <cem@x>");
    let range = ids(&tmp, "HEAD~2..HEAD");
    git(&tmp, &["switch", "-q", "-c", "side", "HEAD~2"]);
    by("dan", "side.txt", "s\n", "side");
    let side = ids(&tmp, "HEAD")[0].clone();
    git(&tmp, &["switch", "-q", "main"]);
    git(&tmp, &["merge", "-q", "--no-ff", "-m", "merge side", "side"]);
    by("eve", "b.txt", "b\n", "above");
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let json = r#"{"groups":[{"subject":"fix: all","body":"","commits":[1,2]}]}"#;
    let plan = repo.suggest_tidy(range, TidyMode::Join, agent(&tmp, "tidy-authors", json), Default::default()).unwrap();
    repo.apply_tidy(plan, false).unwrap();
    assert_eq!(git_out(&tmp, &["log", "--first-parent", "--format=%an %s"]), "eve above\nt merge side\nann fix: all\nt init\n");
    assert_eq!(git_out(&tmp, &["rev-parse", "HEAD~1^2"]).trim(), side);
    assert_eq!(git_out(&tmp, &["log", "-1", "--format=%ad|%b", "--date=iso-strict", "HEAD~2"]).trim(),
               "2020-01-02T03:04:05+03:00|Co-authored-by: bob <bob@x>\nCo-authored-by: Cem <cem@x>");
    assert_eq!(git_out(&tmp, &["status", "--porcelain"]), "");

    // Merges, gaps and commits elsewhere can't be joined.
    let all = ids(&tmp, "HEAD");
    let ask = |ids: Vec<String>| repo.suggest_tidy(ids, TidyMode::Join, agent(&tmp, "tidy-authors", json), Default::default()).unwrap_err();
    let first = |rev: &str| ids(&tmp, rev)[0].clone();
    for wrong in [vec![], vec![first("HEAD"), first("HEAD~1")], vec![first("HEAD"), first("HEAD~2")], vec![side], vec!["0".repeat(40)]] {
        assert!(is(&ask(wrong), "tidy_range"));
    }
    assert_eq!(all.len(), 5);
    sent(&tmp);
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn pushed_commits_need_a_second_yes_and_private_files_stay_private() {
    let (tmp, repo) = messy("tidy-pushed");
    let origin = tmp.with_extension("origin.git");
    let _ = fs::remove_dir_all(&origin);
    git(&tmp, &["init", "-q", "--bare", origin.to_str().unwrap()]);
    git(&tmp, &["remote", "add", "origin", origin.to_str().unwrap()]);
    git(&tmp, &["push", "-q", "origin", "HEAD~3:refs/heads/main"]);
    git(&tmp, &["fetch", "-q"]);
    let plan = plan(&tmp, &repo, "tidy-pushed");
    assert_eq!(plan.commits.iter().map(|c| c.pushed).collect::<Vec<_>>(), [true, false, false]);
    assert!(is(&repo.apply_tidy(plan.clone(), false).unwrap_err(), "tidy_pushed"));
    assert_eq!(subjects(&tmp), "docs, fix2, fix, feat: login, init");
    // Joining only what isn't pushed needs no yes.
    let mut own = plan.clone();
    own.groups = vec![TidyGroup { message: "feat: login".into(), commits: vec![plan.commits[0].id.clone()] },
                      TidyGroup { message: "fix: both".into(), commits: vec![plan.commits[1].id.clone(), plan.commits[2].id.clone()] }];
    repo.apply_tidy(own, false).unwrap();
    repo.undo().unwrap();
    assert_eq!(repo.tidy_hint().unwrap(), None, "main is shared, and part of the run is on it");
    repo.apply_tidy(plan, true).unwrap();
    assert_eq!(subjects(&tmp), "docs, feat: login with three, init");
    sent(&tmp);

    fs::write(tmp.join(".env"), "TOKEN=hunter2\n").unwrap();
    git(&tmp, &["add", ".env"]);
    git(&tmp, &["commit", "-q", "-m", "wip"]);
    let json = r#"{"groups":[{"subject":"","body":"","commits":[1]}]}"#;
    let ask = || repo.suggest_tidy(ids(&tmp, "HEAD~1..HEAD"), TidyMode::Join, agent(&tmp, "tidy-pushed", json), Default::default());
    assert_eq!(ask().unwrap().withheld, [".env"]);
    let request = sent(&tmp);
    assert!(!request.contains("hunter2") && !request.contains(".env"), "{request}");
    git(&tmp, &["config", "otto.ai", "false"]);
    assert!(is(&ask().unwrap_err(), "ai_off"));
    assert_eq!(sent(&tmp), "");
    fs::remove_dir_all(&tmp).unwrap();
    fs::remove_dir_all(&origin).unwrap();
}

#[test]
fn the_first_commit_can_be_joined_too() {
    let tmp = fresh_repo("tidy-root");
    commit_file(&tmp, "a.txt", "1\n", "wip");
    commit_file(&tmp, "a.txt", "2\n", "fix");
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let json = r#"{"groups":[{"subject":"init","body":"","commits":[1,2]}]}"#;
    let plan = repo.suggest_tidy(ids(&tmp, "HEAD"), TidyMode::Join, agent(&tmp, "tidy-root", json), Default::default()).unwrap();
    repo.apply_tidy(plan, false).unwrap();
    assert_eq!(subjects(&tmp), "init");

    // In a shallow clone the oldest commit has a parent that isn't there.
    commit_file(&tmp, "a.txt", "3\n", "more");
    let clone = tmp.with_extension("shallow");
    let _ = fs::remove_dir_all(&clone);
    git(&tmp, &["clone", "-q", "--depth=1", &format!("file://{}", tmp.display()), clone.to_str().unwrap()]);
    let shallow = RepoHandle::open(clone.display().to_string()).unwrap();
    let e = shallow.suggest_tidy(ids(&clone, "HEAD"), TidyMode::Join, agent(&tmp, "tidy-root", json), Default::default()).unwrap_err();
    assert!(is(&e, "tidy_range"), "{e}");
    sent(&tmp);
    fs::remove_dir_all(&clone).unwrap();
    fs::remove_dir_all(&tmp).unwrap();
}
