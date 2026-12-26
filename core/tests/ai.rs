//! The AI features when the agent misbehaves: not installed, failing, answering nonsense, or
//! not allowed to see the files. A fake agent stands in for the CLI.
#![cfg(unix)]

mod common;

use std::fs;

use common::*;
use otto_core::{AgentKind, Confidence, RepoHandle};

const GOOD: &str = r#"echo '{"subject":"feat: add b","body":""}'"#;

/// A repo with one commit and `b.txt` staged. Returns the repo path and its handle.
fn staged_repo(name: &str) -> (std::path::PathBuf, std::sync::Arc<RepoHandle>) {
    let tmp = fresh_repo(name);
    commit_file(&tmp, "a.txt", "a", "init");
    fs::write(tmp.join("b.txt"), "b").unwrap();
    git(&tmp, &["add", "b.txt"]);
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    (tmp, repo)
}

fn message(repo: &RepoHandle, agent: AgentKind) -> String {
    repo.suggest_commit_message(agent, Default::default()).unwrap_err().to_string()
}

#[test]
fn an_agent_that_cannot_be_started_or_fails_is_explained() {
    let (tmp, repo) = staged_repo("ai-broken");
    let e = message(&repo, AgentKind::Custom { command: "/nonexistent/agent".into() });
    assert!(e.contains("could not start the agent"), "{e}");

    let e = message(&repo, fake_agent("ai-fail", "echo 'Please run claude login' >&2; exit 1"));
    assert!(e.contains("The agent failed: Please run claude login"), "{e}");

    // Without stderr, what it printed is the best hint; and a long one is cut.
    let e = message(&repo, fake_agent("ai-fail-out", "echo 'rate limited'; exit 2"));
    assert!(e.contains("rate limited"), "{e}");
    let e = message(&repo, fake_agent("ai-fail-long", "head -c 5000 /dev/zero | tr '\\0' x >&2; exit 1"));
    assert!(e.len() < 700, "{}", e.len());
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn agent_clis_that_are_not_installed_say_so() {
    let (tmp, repo) = staged_repo("ai-missing");
    let installed = otto_core::available_agents();
    for (agent, name) in [(AgentKind::Claude { setup: Default::default() }, "claude"), (AgentKind::Codex { setup: Default::default() }, "codex"), (AgentKind::OpenCode { setup: Default::default() }, "opencode"), (AgentKind::Copilot { setup: Default::default() }, "copilot"), (AgentKind::Grok { setup: Default::default() }, "grok")] {
        if !installed.contains(&agent) {
            let e = message(&repo, agent);
            assert!(e.contains(&format!("`{name}` was not found")), "{e}");
        }
    }
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn answers_that_are_not_usable_never_become_a_commit_message() {
    let (tmp, repo) = staged_repo("ai-nonsense");
    for (name, body, wanted) in [
        ("text", "echo 'I cannot help with that.'", "not valid JSON"),
        ("silent", "true", "not valid JSON"),
        ("empty-subject", r#"echo '{"subject":"  ","body":"b"}'"#, "empty subject"),
        ("no-subject", r#"echo '{"body":"only a body"}'"#, "empty subject"),
        ("wrong-type", r#"echo '{"subject":42,"body":null}'"#, "empty subject"),
    ] {
        let e = message(&repo, fake_agent(&format!("ai-{name}"), body));
        assert!(e.contains(wanted), "{name}: {e}");
    }
    // Chatty but usable: fenced JSON, extra lines in the subject, a body.
    let fenced = fake_agent("ai-fenced", "printf 'Sure!\\n```json\\n{\"subject\":\"fix: a\\\\nignored\",\"body\":\" why \"}\\n```\\n'");
    assert_eq!(repo.suggest_commit_message(fenced, Default::default()).unwrap(), "fix: a\n\nwhy");
    assert_eq!(repo.undo_label(), None, "suggesting changes nothing");
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn the_agent_runs_in_an_empty_folder_and_may_ignore_its_input() {
    let (tmp, repo) = staged_repo("ai-sandbox");
    fs::write(tmp.join("CLAUDE.md"), "secret instructions").unwrap();
    // Neither the repository nor its CLAUDE.md is visible from where the agent runs.
    let agent = fake_agent("ai-cwd", &format!("[ -z \"$(ls -A)\" ] && [ \"$(pwd -P)\" != \"{}\" ] || {{ echo \"cwd: $(pwd) $(ls -A)\" >&2; exit 1; }}\n{GOOD}", tmp.canonicalize().unwrap().display()));
    assert_eq!(repo.suggest_commit_message(agent, Default::default()).unwrap(), "feat: add b");

    // A huge staged file and an agent that never reads stdin: no hang, no error from the closed pipe.
    fs::write(tmp.join("big.txt"), "line of text\n".repeat(20_000)).unwrap();
    git(&tmp, &["add", "big.txt"]);
    assert_eq!(repo.suggest_commit_message(fake_agent("ai-deaf", GOOD), Default::default()).unwrap(), "feat: add b");
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn nothing_is_sent_when_nothing_is_staged_or_a_file_is_excluded_or_ai_is_off() {
    let (tmp, repo) = staged_repo("ai-guard");
    let sent = tmp.with_extension("sent");
    let _ = fs::remove_file(&sent);
    // Records that it ran at all.
    let spy = fake_agent("ai-spy", &format!("touch {}\n{GOOD}", sent.display()));

    git(&tmp, &["reset", "-q"]);
    assert!(message(&repo, spy.clone()).contains("Stage some changes first"));

    fs::write(tmp.join(".env"), "TOKEN=1").unwrap();
    git(&tmp, &["add", ".env", "b.txt"]);
    assert!(message(&repo, spy.clone()).contains(".env is excluded from AI"));
    // The app words these in its own language from the code and arguments.
    match repo.suggest_commit_message(spy.clone(), Default::default()).unwrap_err() {
        otto_core::CoreError::Coded { code, args, msg } => {
            assert_eq!((code.as_str(), args.len()), ("ai_excluded", 2));
            assert_eq!(args[0], ".env");
            assert!(msg.contains("excluded from AI"));
        }
        other => panic!("{other:?}"),
    }

    git(&tmp, &["reset", "-q", ".env"]);
    git(&tmp, &["config", "otto.ai", "false"]);
    assert!(message(&repo, spy.clone()).contains("turned off"));
    assert!(!sent.exists(), "the agent was never started");

    git(&tmp, &["config", "--unset", "otto.ai"]);
    repo.suggest_commit_message(spy, Default::default()).unwrap();
    assert!(sent.exists());
    // A rename out of an excluded name still counts: the diff would show the old file's lines.
    git(&tmp, &["reset", "-q"]);
    git(&tmp, &["mv", "a.txt", "key.pem"]);
    assert!(message(&repo, fake_agent("ai-spy2", GOOD)).contains("excluded"));
    fs::remove_dir_all(&tmp).unwrap();
    let _ = fs::remove_file(&sent);
}

fn conflicted(name: &str) -> (std::path::PathBuf, std::sync::Arc<RepoHandle>) {
    let tmp = fresh_repo(name);
    git(&tmp, &["config", "merge.conflictStyle", "merge"]);
    commit_file(&tmp, "f.txt", "a\nshared\nz\nz\nz\nz\nz\nshared2\n", "base");
    git(&tmp, &["switch", "-q", "-c", "feature"]);
    commit_file(&tmp, "f.txt", "a\nfeature\nz\nz\nz\nz\nz\nfeature2\n", "feature change");
    git(&tmp, &["switch", "-q", "main"]);
    commit_file(&tmp, "f.txt", "a\nmain\nz\nz\nz\nz\nz\nmain2\n", "main change");
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    repo.merge("feature".into()).unwrap();
    (tmp, repo)
}

#[test]
fn conflict_proposals_that_are_wrong_are_flagged_one_by_one() {
    let (tmp, repo) = conflicted("ai-proposals");
    let regions = repo.conflict_regions("f.txt".into()).unwrap();
    assert_eq!(regions.len(), 2);

    // Region 0 still has markers, region 1 is fine but the confidence is unknown, id 7 doesn't exist.
    let agent = fake_agent(
        "ai-mixed",
        r#"cat >/dev/null
cat <<'JSON'
{"resolutions":[
 {"id":0,"resolution":"<<<<<<< HEAD\nx\n","explanation":"oops","confidence":"high"},
 {"id":1,"resolution":"both2","explanation":"ok","confidence":"certain"},
 {"id":7,"resolution":"nope","explanation":"stray","confidence":"high"}]}
JSON"#,
    );
    let p = repo.propose_resolutions("f.txt".into(), agent).unwrap();
    assert_eq!(p.len(), 2, "one proposal per region, whatever the agent invents");
    assert_eq!(p[0].resolution, None);
    assert!(p[0].error.as_deref().unwrap().contains("conflict markers"));
    assert_eq!(p[0].confidence, Confidence::Low, "a rejected proposal is never shown as high confidence");
    assert_eq!(p[1].resolution.as_deref(), Some("both2\n"));
    assert_eq!(p[1].confidence, Confidence::Low, "unknown confidence is treated as low");
    assert_eq!(p[1].error, None);

    // No resolutions at all, or a broken answer.
    let none = repo.propose_resolutions("f.txt".into(), fake_agent("ai-none", "echo '{}'")).unwrap();
    assert!(none.iter().all(|x| x.resolution.is_none() && x.error.as_deref().unwrap().contains("skipped")));
    assert!(repo.propose_resolutions("f.txt".into(), fake_agent("ai-bad", "echo nope")).is_err());
    assert!(repo.propose_resolutions("f.txt".into(), fake_agent("ai-exit", "exit 1")).is_err());
    assert!(fs::read_to_string(tmp.join("f.txt")).unwrap().contains("<<<<<<<"), "the file is never touched");
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn conflict_proposals_need_a_conflicted_file_and_an_allowed_one() {
    let (tmp, repo) = conflicted("ai-noconflict");
    fs::write(tmp.join("plain.txt"), "no markers here\n").unwrap();
    let agent = fake_agent("ai-unused", "echo '{\"resolutions\":[]}'");
    let e = repo.propose_resolutions("plain.txt".into(), agent.clone()).unwrap_err().to_string();
    assert!(e.contains("has no conflict markers"), "{e}");
    assert!(repo.propose_resolutions("gone.txt".into(), agent.clone()).is_err());
    git(&tmp, &["config", "otto.ai", "false"]);
    assert!(repo.propose_resolutions("f.txt".into(), agent).unwrap_err().to_string().contains("turned off"));
    fs::remove_dir_all(&tmp).unwrap();
}
