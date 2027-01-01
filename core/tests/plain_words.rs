//! Git operations in plain words, with a fake agent: what it is told, which steps are accepted, and what
//! running and undoing them does.
#![cfg(unix)]

mod common;

use std::{fs, path::Path};

use common::*;
use otto_core::{AgentKind, CoreError, GitAction, GitPlan, GitStep, RepoHandle, ResetMode, StepWarning};
use serde_json::{Value, json};

/// A step as an agent writes it: every field is there.
fn step(operation: &str, fields: Value) -> Value {
    let mut step = json!({ "operation": operation, "name": "", "new_name": "", "target": "", "commits": [], "mode": "", "message": "" });
    for (k, v) in fields.as_object().unwrap() {
        step[k] = v.clone();
    }
    step
}

/// An agent that answers with these steps, and keeps what it was sent in `<repo>.sent`.
fn agent(tmp: &Path, steps: &[Value]) -> AgentKind {
    answering(tmp, json!({ "summary": "It happens.", "left_out": if steps.is_empty() { "Pushing can't be done here." } else { "" }, "steps": steps }))
}

fn answering(tmp: &Path, answer: Value) -> AgentKind {
    fake_agent(tmp.file_name().unwrap().to_str().unwrap(), &format!("cat >> '{}'\ncat <<'JSON'\n{answer}\nJSON", tmp.with_extension("sent").display()))
}

fn plan(repo: &RepoHandle, tmp: &Path, steps: &[Value]) -> Result<GitPlan, CoreError> {
    repo.plan_git("do it".into(), vec![], agent(tmp, steps), Default::default())
}

fn refusal(repo: &RepoHandle, tmp: &Path, steps: &[Value]) -> String {
    plan(repo, tmp, steps).unwrap_err().to_string()
}

fn open(tmp: &Path) -> std::sync::Arc<RepoHandle> {
    RepoHandle::open(tmp.display().to_string()).unwrap()
}

fn subjects(tmp: &Path, rev: &str) -> String {
    git_out(tmp, &["log", "--format=%s", rev]).lines().collect::<Vec<_>>().join(",")
}

/// Everything an undo has to bring back.
fn state(tmp: &Path) -> String {
    [&["for-each-ref", "--format=%(refname) %(objectname)", "refs/heads", "refs/stash"][..], &["symbolic-ref", "HEAD"], &["status", "--porcelain"], &["diff", "HEAD"], &["diff", "--cached"]].map(|a| git_out(tmp, a)).join("\n")
}

fn three_commits(name: &str) -> std::path::PathBuf {
    let tmp = fresh_repo(name);
    for n in ["one", "two", "three"] {
        commit_file(&tmp, &format!("{n}.txt"), n, n);
    }
    tmp
}

#[test]
fn only_metadata_is_sent_and_nothing_when_ai_is_off() {
    let tmp = three_commits("pw-sent");
    commit_file(&tmp, "private-name.txt", "secret contents\n", "four\n\nWith a reason.");
    git(&tmp, &["branch", "side", "HEAD~1"]);
    git(&tmp, &["tag", "v1"]);
    fs::write(tmp.join("private-name.txt"), "secret contents\nsecret change\n").unwrap();
    fs::write(tmp.join("new-name.txt"), "secret too\n").unwrap();
    let repo = open(&tmp);
    let one = git_out(&tmp, &["rev-parse", "HEAD~3"]).trim().to_string();
    let p = repo.plan_git("Make it so".into(), vec![one.clone()], agent(&tmp, &[]), Default::default()).unwrap();
    assert_eq!((p.steps.len(), p.left_out.as_str()), (0, "Pushing can't be done here."));
    let sent = fs::read_to_string(tmp.with_extension("sent")).unwrap();
    for there in ["Make it so", "Checked-out branch: main", "0 staged, 1 changed but not staged, 1 new", "  side: ", "  v1: ", "With a reason.", &format!("{} one", &one[..10])] {
        assert!(sent.contains(there), "{there} is missing in {sent}");
    }
    assert!(!sent.contains("secret") && !sent.contains("-name.txt"), "{sent}");

    fs::remove_file(tmp.with_extension("sent")).unwrap();
    git(&tmp, &["config", "otto.ai", "false"]);
    assert!(refusal(&repo, &tmp, &[step("fetch", json!({}))]).contains("turned off"));
    assert!(!tmp.with_extension("sent").exists());
}

#[test]
fn what_otto_does_not_know_is_refused() {
    let tmp = three_commits("pw-refused");
    git(&tmp, &["branch", "side"]);
    let repo = open(&tmp);
    let before = state(&tmp);
    for (steps, why) in [
        (vec![step("push", json!({}))], "no operation \"push\""),
        (vec![step("checkout", json!({ "name": "nope" }))], "no local branch \"nope\""),
        (vec![step("checkout", json!({ "name": "--orphan" }))], "no local branch"),
        (vec![step("merge", json!({ "target": "--abort" }))], "no branch, tag or commit"),
        (vec![step("merge", json!({ "target": "HEAD@{1}" }))], "no branch, tag or commit"),
        (vec![step("reset", json!({ "target": "HEAD~9", "mode": "soft" }))], "no commit HEAD~9"),
        (vec![step("reset", json!({ "target": "HEAD^{/one}", "mode": "soft" }))], "not a commit's id"),
        (vec![step("reset", json!({ "target": "HEAD~1", "mode": "all" }))], "mode can't be \"all\""),
        (vec![step("revert", json!({ "commits": ["deadbeef"] }))], "no commit deadbeef"),
        (vec![step("create_branch", json!({ "name": "-f" }))], "can't be a branch's name"),
        (vec![step("create_branch", json!({ "name": "side" }))], "already"),
        (vec![step("delete_branch", json!({ "name": "main" }))], "checked out"),
        (vec![step("squash", json!({ "commits": ["HEAD", "HEAD~2"], "message": "x" }))], "don't follow each other"),
        (vec![step("commit", json!({ "mode": "all", "message": "x" }))], "no changes to commit"),
        (vec![step("drop_stash", json!({ "name": "1" }))], "no stash 1"),
        (vec![step("apply_stash", json!({ "name": "new", "mode": "pop" }))], "no earlier step makes a stash"),
        (vec![step("pull", json!({}))], "no branch on a remote"),
        (vec![step("revert", json!({ "commits": ["HEAD"] })), step("reset", json!({ "target": "HEAD~1", "mode": "soft" }))], "step 2 (reset): HEAD is a commit that an earlier step makes"),
    ] {
        let said = refusal(&repo, &tmp, &steps);
        assert!(said.contains(why), "{said} doesn't say {why}");
    }
    assert!(repo.plan_git("x".into(), vec![], answering(&tmp, json!({ "summary": "", "left_out": "", "steps": [] })), Default::default()).is_err());
    assert_eq!(state(&tmp), before);
    assert_eq!(repo.undo_label(), None);
}

#[test]
fn commits_move_to_a_new_branch_and_back_with_one_undo() {
    let tmp = three_commits("pw-move");
    fs::write(tmp.join("one.txt"), "edited").unwrap();
    let (repo, before) = (open(&tmp), state(&tmp));
    let p = plan(&repo, &tmp, &[
        step("create_branch", json!({ "name": "later", "mode": "stay" })),
        step("reset", json!({ "target": "HEAD~2", "mode": "keep" })),
        step("checkout", json!({ "name": "later" })),
    ]).unwrap();
    assert_eq!(state(&tmp), before, "a plan changes nothing");
    assert_eq!(p.steps[1].commits.iter().map(|c| c.summary.as_str()).collect::<Vec<_>>(), ["three", "two"]);
    assert!(p.steps.iter().all(|s| s.warnings.is_empty()));
    let run = repo.run_git_plan(p).unwrap();
    assert_eq!((run.done, run.conflicts, run.problem), (3, false, None));
    assert_eq!((subjects(&tmp, "main").as_str(), subjects(&tmp, "HEAD").as_str()), ("one", "three,two,one"));
    assert_eq!(fs::read_to_string(tmp.join("one.txt")).unwrap(), "edited");
    assert_eq!(repo.undo_label().as_deref(), Some("“do it”"));
    repo.undo().unwrap();
    assert_eq!(state(&tmp), before);
    assert_eq!(repo.undo_label(), None, "nothing of it is left to undo");
}

#[test]
fn every_kind_of_step_runs_and_is_undone() {
    let tmp = three_commits("pw-all");
    git(&tmp, &["switch", "-q", "-c", "side", "HEAD~1"]);
    commit_file(&tmp, "side.txt", "s", "side work");
    git(&tmp, &["switch", "-q", "main"]);
    fs::write(tmp.join("one.txt"), "edited").unwrap();
    git(&tmp, &["add", "one.txt"]);
    fs::write(tmp.join("new.txt"), "new").unwrap();
    let (repo, before) = (open(&tmp), state(&tmp));
    let side = git_out(&tmp, &["rev-parse", "side"]).trim().to_string();
    let p = plan(&repo, &tmp, &[
        step("stash", json!({ "message": "aside" })),
        step("squash", json!({ "commits": ["HEAD", "HEAD~1"], "message": "two and three" })),
        step("cherry_pick", json!({ "commits": [side[..8]] })),
        step("apply_stash", json!({ "name": "new", "mode": "pop" })),
        step("commit", json!({ "mode": "all", "message": "edits" })),
        step("amend", json!({ "mode": "staged", "message": "my edits" })),
        step("rename_branch", json!({ "name": "side", "new_name": "old-side" })),
        step("merge", json!({ "target": "old-side" })),
        step("delete_branch", json!({ "name": "old-side" })),
        step("fetch", json!({})),
        step("create_branch", json!({ "name": "next", "mode": "switch" })),
    ]).unwrap();
    assert_eq!((p.steps[0].files, p.steps[4].files), (2, 0), "how many files come back isn't known");
    let run = repo.run_git_plan(p).unwrap();
    assert_eq!((run.done, run.problem), (11, None));
    assert!(subjects(&tmp, "next").starts_with("Merge branch 'old-side'"), "{}", subjects(&tmp, "next"));
    assert_eq!(git_out(&tmp, &["log", "--first-parent", "--format=%s", "--skip=1"]), "my edits\nside work\ntwo and three\none\n");
    assert_eq!(git_out(&tmp, &["status", "--porcelain"]), "");
    assert_eq!(git_out(&tmp, &["branch", "--format=%(refname:short)"]), "main\nnext\n");
    repo.undo().unwrap();
    assert_eq!(state(&tmp).replace(&git_out(&tmp, &["rev-parse", "-q", "--verify", "refs/stash"]), ""), before);
}

#[test]
fn a_merge_is_reverted_or_undone_with_its_files_kept() {
    let tmp = three_commits("pw-merge");
    git(&tmp, &["switch", "-q", "-c", "side"]);
    commit_file(&tmp, "side.txt", "s", "side work");
    git(&tmp, &["switch", "-q", "main"]);
    git(&tmp, &["merge", "-q", "--no-ff", "--no-edit", "side"]);
    let (repo, before) = (open(&tmp), state(&tmp));
    let p = plan(&repo, &tmp, &[step("reset", json!({ "target": "HEAD^1", "mode": "mixed" }))]).unwrap();
    repo.run_git_plan(p).unwrap();
    assert_eq!((subjects(&tmp, "HEAD").as_str(), git_out(&tmp, &["status", "--porcelain"]).as_str()), ("three,two,one", "?? side.txt\n"));
    assert!(repo.undo_label().unwrap().starts_with("Mixed Reset to"), "a single step keeps its own name");
    repo.undo().unwrap();
    assert_eq!(state(&tmp), before);

    let p = plan(&repo, &tmp, &[step("revert", json!({ "commits": ["HEAD~1", "HEAD"] }))]).unwrap();
    let GitAction::Revert { id } = &p.steps[0].action else { panic!() };
    assert_eq!((p.steps.len(), id.as_str()), (2, git_out(&tmp, &["rev-parse", "main"]).trim()), "the newest first");
    assert_eq!(repo.run_git_plan(p).unwrap().done, 2);
    assert!(!tmp.join("side.txt").exists() && !tmp.join("three.txt").exists());
    repo.undo().unwrap();
    assert_eq!(state(&tmp), before);
}

#[test]
fn a_failed_step_stops_the_run_and_the_ones_before_are_undone() {
    let tmp = three_commits("pw-fail");
    fs::write(tmp.join("new.txt"), "new").unwrap();
    let hook = tmp.join(".git/hooks/pre-commit");
    fs::create_dir_all(hook.parent().unwrap()).unwrap();
    fs::write(&hook, "#!/bin/sh\necho not today >&2\nexit 1\n").unwrap();
    fs::set_permissions(&hook, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
    let (repo, before) = (open(&tmp), state(&tmp));
    let p = plan(&repo, &tmp, &[
        step("create_branch", json!({ "name": "work", "mode": "switch" })),
        step("commit", json!({ "mode": "all", "message": "new" })),
        step("checkout", json!({ "name": "main" })),
    ]).unwrap();
    let run = repo.run_git_plan(p).unwrap();
    assert_eq!((run.done, run.conflicts), (1, false));
    assert!(run.problem.unwrap().to_string().contains("not today"));
    assert_eq!(git_out(&tmp, &["branch", "--show-current"]), "work\n", "the third step did not run");
    repo.undo().unwrap();
    assert_eq!(state(&tmp), before);
}

#[test]
fn conflicts_stop_the_run() {
    let tmp = three_commits("pw-conflict");
    git(&tmp, &["switch", "-q", "-c", "side"]);
    commit_file(&tmp, "one.txt", "theirs", "theirs");
    git(&tmp, &["switch", "-q", "main"]);
    commit_file(&tmp, "one.txt", "ours", "ours");
    let (repo, before) = (open(&tmp), state(&tmp));
    let steps = [step("create_branch", json!({ "name": "backup", "mode": "stay" })), step("merge", json!({ "target": "side" })), step("delete_branch", json!({ "name": "side" }))];
    let p = plan(&repo, &tmp, &steps).unwrap();
    assert_eq!(p.steps[1].count, 1);
    let run = repo.run_git_plan(p).unwrap();
    assert_eq!((run.done, run.conflicts, run.problem), (1, true, None));
    assert_eq!(repo.operation_state().unwrap().unwrap().conflicted, ["one.txt"]);
    assert!(refusal(&repo, &tmp, &[step("fetch", json!({}))]).contains("in progress"));
    repo.undo().unwrap();
    assert_eq!(state(&tmp), before);
}

#[test]
fn a_pull_with_conflicts_is_undone_too() {
    let tmp = three_commits("pw-pull");
    let other = std::env::temp_dir().join(format!("otto-pw-pull-other-{}", std::process::id()));
    let _ = fs::remove_dir_all(&other);
    git(&tmp, &["clone", "-q", ".", other.to_str().unwrap()]);
    for kv in [["user.name", "t"], ["user.email", "t@t"]] {
        git(&other, &["config", kv[0], kv[1]]);
    }
    commit_file(&tmp, "one.txt", "theirs", "theirs");
    commit_file(&other, "one.txt", "ours", "ours");
    let (repo, before) = (open(&other), state(&other));
    let p = plan(&repo, &tmp, &[step("pull", json!({}))]).unwrap();
    let run = repo.run_git_plan(p).unwrap();
    assert_eq!((run.done, run.conflicts, run.problem), (0, true, None));
    assert_eq!(repo.undo_label().as_deref(), Some("Pull"));
    repo.undo().unwrap();
    assert_eq!(state(&other), before);

    // Commits the remote has: the plan says that the next push has to be forced.
    let p = plan(&repo, &tmp, &[step("reset", json!({ "target": "origin/main~1", "mode": "hard" }))]).unwrap();
    assert_eq!(p.steps[0].warnings, [StepWarning::Pushed]);
    let p = plan(&repo, &tmp, &[step("reset", json!({ "target": "origin/main", "mode": "hard" }))]).unwrap();
    assert!(p.steps[0].warnings.is_empty());
    assert_eq!(p.steps[0].action, GitAction::Reset { target: "origin/main".into(), mode: ResetMode::Hard });
}

#[test]
fn what_loses_something_is_said_and_an_old_plan_is_refused() {
    let tmp = three_commits("pw-warn");
    git(&tmp, &["switch", "-q", "-c", "side"]);
    commit_file(&tmp, "side.txt", "s", "side work");
    git(&tmp, &["switch", "-q", "main"]);
    git(&tmp, &["branch", "merged"]);
    fs::write(tmp.join("one.txt"), "edited").unwrap();
    let (repo, before) = (open(&tmp), state(&tmp));
    let p = plan(&repo, &tmp, &[step("reset", json!({ "target": "HEAD", "mode": "hard" })), step("delete_branch", json!({ "name": "side" })), step("delete_branch", json!({ "name": "merged" }))]).unwrap();
    assert_eq!(p.steps.iter().map(|s| s.warnings.clone()).collect::<Vec<_>>(), [vec![StepWarning::Uncommitted], vec![StepWarning::Unmerged], vec![]]);
    assert_eq!(repo.run_git_plan(p.clone()).unwrap().done, 3);
    repo.undo().unwrap();
    assert_eq!(state(&tmp), before);

    git(&tmp, &["branch", "-f", "side", "main"]);
    let e = repo.run_git_plan(p).unwrap_err();
    assert!(matches!(&e, CoreError::Coded { code, .. } if code == "plan_stale"), "{e}");

    let p = plan(&repo, &tmp, &[step("create_branch", json!({ "name": "x", "mode": "stay" })), step("commit", json!({ "mode": "all" }))]).unwrap();
    assert!(repo.run_git_plan(p).unwrap_err().to_string().contains("message is empty"));
    assert_eq!(git_out(&tmp, &["branch", "--list", "x"]), "", "it is asked for before anything runs");
}

#[test]
fn a_branch_deleted_after_its_merge_loses_nothing() {
    let tmp = three_commits("pw-merged");
    git(&tmp, &["branch", "other"]);
    for name in ["side", "apart"] {
        git(&tmp, &["switch", "-q", "-c", name, "main"]);
        commit_file(&tmp, &format!("{name}.txt"), name, &format!("{name} work"));
    }
    git(&tmp, &["switch", "-q", "main"]);
    commit_file(&tmp, "main.txt", "m", "main work");
    let (repo, before) = (open(&tmp), state(&tmp));
    let delete = |name: &str| step("delete_branch", json!({ "name": name }));
    let merge = || step("merge", json!({ "target": "side" }));
    let p = plan(&repo, &tmp, &[merge(), delete("side"), delete("apart"), delete("other")]).unwrap();
    let said = |s: &GitStep| (s.commits.iter().map(|c| c.summary.clone()).collect::<Vec<_>>().join(","), s.warnings.clone());
    assert_eq!(p.steps[1..].iter().map(said).collect::<Vec<_>>(), [(String::new(), vec![]), ("apart work".into(), vec![StepWarning::Unmerged]), (String::new(), vec![])]);
    assert_eq!(repo.run_git_plan(p).unwrap().done, 4);
    repo.undo().unwrap();
    assert_eq!(state(&tmp), before);

    // Rewritten, not merged: the branch has the only copy of the old commit.
    git(&tmp, &["branch", "-f", "other", "main"]);
    let p = plan(&repo, &tmp, &[step("amend", json!({ "message": "again", "mode": "staged" })), delete("other")]).unwrap();
    assert_eq!(said(&p.steps[1]), ("main work".into(), vec![StepWarning::Unmerged]));
}

/// With the signed-in Claude Code: `cargo test -p otto-core --test plain_words real_claude -- --ignored --nocapture`
#[test]
#[ignore]
fn real_claude_turns_requests_into_steps() {
    let tmp = three_commits("pw-real");
    fs::write(tmp.join("one.txt"), "edited").unwrap();
    let repo = open(&tmp);
    let agent = || AgentKind::Claude { setup: Default::default() };
    for (request, last) in [("son iki commiti birleştir", "squash"), ("move the last commit to a new branch called later", "reset"), ("undo the last commit but keep the files", "reset"), ("her şeyi 'düzenleme' diye commit'le ve pushla", "commit")] {
        let p = repo.plan_git(request.into(), vec![], agent(), Default::default()).unwrap();
        println!("{request}\n  {}\n  left out: {}\n  {:#?}", p.summary, p.left_out, p.steps.iter().map(|s| &s.action).collect::<Vec<_>>());
        let has = p.steps.iter().any(|s| match (&s.action, last) {
            (GitAction::Squash { ids, message }, "squash") => ids.len() == 2 && !message.is_empty(),
            (GitAction::Reset { mode, .. }, "reset") => *mode != ResetMode::Hard,
            (GitAction::Commit { message, .. }, "commit") => message == "düzenleme" && !p.left_out.is_empty(),
            _ => false,
        });
        assert!(has, "{p:?}");
        let before = state(&tmp);
        assert_eq!(repo.run_git_plan(p).unwrap().problem, None);
        repo.undo().unwrap();
        assert_eq!(state(&tmp), before);
    }
    let p = repo.plan_git("force push main".into(), vec![], agent(), Default::default()).unwrap();
    assert!(p.steps.is_empty() && !p.left_out.is_empty(), "{p:?}");
}
