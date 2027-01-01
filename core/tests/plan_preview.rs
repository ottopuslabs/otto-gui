//! What a plan makes of the history, shown before it runs: compared with what running it then gives.
#![cfg(unix)]

mod common;

use std::{fs, path::Path, sync::Arc};

use common::*;
use otto_core::{AgentKind, CoreError, GitAction, GitPlan, GitPreview, GitStep, ExpectedConflict, LogRow, LogScope, RepoHandle, ResetMode};

fn plan(actions: Vec<GitAction>) -> GitPlan {
    let steps = actions.into_iter().map(|action| GitStep { action, commits: vec![], count: 0, files: 0, warnings: vec![] }).collect();
    GitPlan { request: "do it".into(), summary: String::new(), left_out: String::new(), steps, pins: vec![] }
}

fn open(tmp: &Path) -> Arc<RepoHandle> {
    RepoHandle::open(tmp.display().to_string()).unwrap()
}

fn id(tmp: &Path, rev: &str) -> String {
    git_out(tmp, &["rev-parse", rev]).trim().into()
}

fn branch(name: &str, checkout: bool) -> GitAction {
    GitAction::CreateBranch { name: name.into(), start: None, checkout }
}

fn commit(message: &str) -> GitAction {
    GitAction::Commit { message: message.into(), all: true }
}

fn subjects(preview: &GitPreview, ids: &[String]) -> Vec<String> {
    preview.rows.iter().filter(|r| ids.contains(&r.id)).map(|r| r.summary.clone()).collect()
}

/// main: one, two, three. side (from two): side one, side two.
fn forked(name: &str) -> std::path::PathBuf {
    let tmp = fresh_repo(name);
    for n in ["one", "two"] {
        commit_file(&tmp, &format!("{n}.txt"), n, n);
    }
    git(&tmp, &["switch", "-q", "-c", "side"]);
    for n in ["side one", "side two"] {
        commit_file(&tmp, &format!("{n}.txt"), n, n);
    }
    git(&tmp, &["switch", "-q", "main"]);
    commit_file(&tmp, "three.txt", "three", "three");
    tmp
}

/// The preview has the commits that are there after the run, with their branches, and those that go.
fn comes_true(name: &str, changed: bool, actions: impl Fn(&Path) -> Vec<GitAction>, coming: &[&str], leaving: &[&str]) {
    let tmp = forked(name);
    if changed {
        fs::write(tmp.join("new.txt"), "new").unwrap();
    }
    let (repo, plan) = (open(&tmp), plan(actions(&tmp)));
    let refs = git_out(&tmp, &["for-each-ref"]);
    let p = repo.preview_git_plan(plan.clone(), LogScope::All, 100).unwrap();
    assert_eq!(git_out(&tmp, &["for-each-ref"]), refs, "{name}: only looked at");
    assert_eq!((subjects(&p, &p.coming), subjects(&p, &p.leaving)), (coming.iter().map(|s| s.to_string()).collect(), leaving.iter().map(|s| s.to_string()).collect()), "{name}");

    let run = repo.run_git_plan(plan.clone()).unwrap();
    assert_eq!((run.done as usize, run.problem), (plan.steps.len(), None), "{name}");
    let now = repo.log(0, 100, LogScope::All).unwrap();
    let plain = |r: &LogRow| (r.summary.clone(), r.refs.clone(), r.is_head);
    let (mut seen, mut real): (Vec<_>, Vec<_>) = (p.rows.iter().filter(|r| !p.leaving.contains(&r.id)).map(plain).collect(), now.iter().map(plain).collect());
    if leaving.is_empty() {
        // The same graph too, line by line.
        let drawn = |r: &LogRow| (r.summary.clone(), r.col, r.top.clone(), r.bottom.clone());
        assert_eq!(p.rows.iter().map(drawn).collect::<Vec<_>>(), now.iter().map(drawn).collect::<Vec<_>>(), "{name}");
    }
    seen.sort();
    real.sort();
    assert_eq!(seen, real, "{name}");
    assert_eq!(p.branch, git_out(&tmp, &["branch", "--show-current"]).trim(), "{name}");
    if let Some(n) = p.changes {
        assert_eq!(n as usize, git_out(&tmp, &["status", "--porcelain"]).lines().count(), "{name}");
    }
}

#[test]
fn new_commits_come_true() {
    comes_true("pv-commit", true, |_| vec![branch("work", true), commit("new work")], &["new work"], &[]);
    comes_true("pv-commit-back", true, |_| vec![branch("work", true), commit("new work"), GitAction::Checkout { branch: "main".into(), remote: false }], &["new work"], &[]);
    comes_true("pv-amend", true, |_| vec![GitAction::Amend { message: String::new(), all: true }], &["three"], &["three"]);
    comes_true("pv-revert", false, |t| vec![GitAction::Revert { id: id(t, "main") }], &["Revert \"three\""], &[]);
    comes_true("pv-pick", false, |t| vec![GitAction::CherryPick { ids: vec![id(t, "side~1"), id(t, "side")] }], &["side two", "side one"], &[]);
}

#[test]
fn merges_and_rebases_come_true() {
    comes_true("pv-merge", false, |_| vec![GitAction::Merge { branch: "side".into() }, GitAction::DeleteBranch { name: "side".into() }], &["Merge branch 'side'"], &[]);
    comes_true("pv-ff", false, |_| vec![branch("next", true), GitAction::Merge { branch: "side".into() }, GitAction::Checkout { branch: "main".into(), remote: false }, GitAction::Merge { branch: "next".into() }], &["Merge branch 'side' into next"], &[]);
    comes_true("pv-rebase", false, |_| vec![GitAction::Checkout { branch: "side".into(), remote: false }, GitAction::Rebase { onto: "main".into() }], &["side two", "side one"], &["side two", "side one"]);
    comes_true("pv-rebased-merge", false, |_| {
        vec![GitAction::Checkout { branch: "side".into(), remote: false }, GitAction::Rebase { onto: "main".into() }, GitAction::Checkout { branch: "main".into(), remote: false }, GitAction::Merge { branch: "side".into() }]
    }, &["side two", "side one"], &["side two", "side one"]);
}

#[test]
fn what_leaves_the_history_is_said() {
    comes_true("pv-reset", false, |t| vec![GitAction::Reset { target: id(t, "main~1"), mode: ResetMode::Keep }], &[], &["three"]);
    comes_true("pv-soft", true, |t| vec![branch("later", false), GitAction::Reset { target: id(t, "main~1"), mode: ResetMode::Mixed }], &[], &[]);
    comes_true("pv-move", false, |t| vec![branch("later", false), GitAction::Reset { target: id(t, "main~1"), mode: ResetMode::Keep }], &[], &[]);
    comes_true("pv-delete", false, |_| vec![GitAction::DeleteBranch { name: "side".into() }], &[], &["side two", "side one"]);
    comes_true("pv-rename", false, |_| vec![GitAction::RenameBranch { name: "side".into(), new_name: "apart".into() }], &[], &[]);
    comes_true("pv-squash", false, |t| vec![GitAction::Squash { ids: vec![id(t, "main~2"), id(t, "main~1")], message: "both\n\nbody".into() }], &["three", "both"], &["three"]);
}

#[test]
fn a_commit_on_a_remote_or_outside_the_scope_is_shown_as_it_is() {
    let tmp = forked("pv-remote");
    git(&tmp, &["update-ref", "refs/remotes/origin/main", "main"]);
    let repo = open(&tmp);
    let reset = plan(vec![GitAction::Reset { target: id(&tmp, "main~1"), mode: ResetMode::Soft }]);
    let p = repo.preview_git_plan(reset, LogScope::Local, 100).unwrap();
    assert_eq!((p.rows.iter().filter(|r| r.summary == "three").count(), p.leaving.len(), p.changes), (1, 0, Some(1)), "the remote still has it");

    // Only the checked-out branch is in sight, and the steps are about another one.
    let p = repo.preview_git_plan(plan(vec![GitAction::DeleteBranch { name: "side".into() }]), LogScope::Current, 100).unwrap();
    assert_eq!(subjects(&p, &p.leaving), ["side two", "side one"]);
    let p = repo.preview_git_plan(plan(vec![GitAction::Fetch]), LogScope::Current, 100).unwrap();
    assert_eq!(p.rows, repo.log(0, 100, LogScope::Current).unwrap());
}

#[test]
fn likely_conflicts_are_found_without_touching_anything() {
    let tmp = forked("pv-conflict");
    commit_file(&tmp, "side one.txt", "ours", "ours");
    commit_file(&tmp, "three.txt", "3", "3");
    let (repo, side, three) = (open(&tmp), id(&tmp, "side~1"), id(&tmp, "main~2"));
    let before = git_out(&tmp, &["status", "--porcelain"]);
    let found = |actions: Vec<GitAction>| repo.preview_git_plan(plan(actions), LogScope::All, 100).unwrap().conflicts;
    let at = |step, file: &str| vec![ExpectedConflict { step, files: vec![file.into()] }];
    assert_eq!(found(vec![branch("backup", false), GitAction::Merge { branch: "side".into() }]), at(1, "side one.txt"));
    assert_eq!(found(vec![GitAction::Rebase { onto: "side".into() }]), at(0, "side one.txt"));
    assert_eq!(found(vec![GitAction::CherryPick { ids: vec![side] }]), at(0, "side one.txt"));
    assert_eq!(found(vec![GitAction::CherryPick { ids: vec![id(&tmp, "side")] }]), []);
    assert_eq!(found(vec![GitAction::Revert { id: three }]), at(0, "three.txt"));
    assert_eq!(found(vec![GitAction::Revert { id: id(&tmp, "main") }]), []);
    assert_eq!(git_out(&tmp, &["status", "--porcelain"]), before);
}

#[test]
fn the_first_commit_has_a_preview() {
    let tmp = fresh_repo("pv-first");
    fs::write(tmp.join("a"), "a").unwrap();
    let p = open(&tmp).preview_git_plan(plan(vec![commit("")]), LogScope::All, 100).unwrap();
    assert_eq!((p.rows.len(), p.coming.len(), p.rows[0].refs.as_slice(), p.changes), (1, 1, &["main".to_string()][..], Some(0)));
}

#[test]
fn a_branch_gets_another_name_in_every_step() {
    let tmp = forked("pv-name");
    let repo = open(&tmp);
    let p = plan(vec![branch("work", true), commit("x"), GitAction::Checkout { branch: "main".into(), remote: false }, GitAction::Merge { branch: "work".into() }, GitAction::DeleteBranch { name: "work".into() }, branch("work2", false)]);
    let renamed = repo.rename_in_git_plan(p.clone(), 0, " better ".into()).unwrap();
    assert_eq!((&renamed.steps[0].action, &renamed.steps[3].action), (&branch("better", true), &GitAction::Merge { branch: "better".into() }));
    assert_eq!(renamed.steps[4].action, GitAction::DeleteBranch { name: "better".into() });
    let code = |step, name: &str| match repo.rename_in_git_plan(p.clone(), step, name.into()).unwrap_err() {
        CoreError::Coded { code, .. } => code,
        e => panic!("{e}"),
    };
    assert_eq!([code(0, ""), code(0, "a b"), code(0, "side"), code(0, "work2")], ["branch_name", "branch_name", "branch_taken", "branch_taken"]);
}

#[test]
fn a_message_is_written_from_all_changes() {
    let tmp = forked("pv-message");
    fs::write(tmp.join("new.txt"), "brand new line\n").unwrap();
    let sent = tmp.with_extension("sent");
    let agent: AgentKind = fake_agent("pv-message", &format!("cat > '{}'\necho '{{\"subject\":\"Add it\",\"body\":\"\"}}'", sent.display()));
    let repo = open(&tmp);
    let p = plan(vec![branch("work", true), commit(""), GitAction::Squash { ids: vec![id(&tmp, "main~1"), id(&tmp, "main")], message: String::new() }]);
    assert_eq!(repo.suggest_step_message(p.clone(), 1, agent.clone(), Default::default()).unwrap(), "Add it");
    assert!(fs::read_to_string(&sent).unwrap().contains("+brand new line"));
    repo.suggest_step_message(p, 2, agent, Default::default()).unwrap();
    let told = fs::read_to_string(&sent).unwrap();
    assert!(told.contains("+three") && told.contains("+two") && !told.contains("brand new"));
}
