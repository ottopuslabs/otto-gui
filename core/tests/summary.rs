//! AI texts with a fake agent: what is sent, and what becomes of the answer.
#![cfg(unix)]

mod common;

use std::{fs, path::Path};

use common::*;
use otto_core::{AgentKind, ChangeSummary, CoreError, PullRequestDraft, PullRequestPlace, RepoHandle};

fn writer(tmp: &Path, name: &str, json: &str) -> AgentKind {
    fake_agent(name, &format!("cat > '{}'\ncat <<'JSON'\n{json}\nJSON", tmp.with_extension("sent").display()))
}

/// What the agent got; None when it wasn't asked.
fn sent(tmp: &Path) -> Option<String> {
    let file = tmp.with_extension("sent");
    let text = fs::read_to_string(&file).ok();
    let _ = fs::remove_file(file);
    text
}

/// Since the checkpoint: a.txt changed and committed, new.txt untracked, .env secret.
fn changed(name: &str) -> (std::path::PathBuf, std::sync::Arc<RepoHandle>, String) {
    let tmp = fresh_repo(name);
    commit_file(&tmp, "a.txt", "one\n", "init");
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    repo.create_checkpoint("before".into()).unwrap();
    let id = repo.checkpoints().unwrap()[0].id.clone();
    commit_file(&tmp, "a.txt", "two\n", "change a");
    fs::write(tmp.join("new.txt"), "fresh\n").unwrap();
    fs::write(tmp.join(".env"), "TOKEN=1\n").unwrap();
    (tmp, repo, id)
}

fn summarize(repo: &RepoHandle, id: &str, agent: AgentKind) -> Result<ChangeSummary, CoreError> {
    let tree = repo.checkpoint_changes(id.into()).unwrap().tree;
    repo.summarize_checkpoint(id.into(), tree, "Turkish".into(), agent, Default::default())
}

const ANSWER: &str = r#"{"title":"Add new","text":"Two files.","points":[
    {"text":"Both","files":["new.txt","a.txt","made/up.txt"]},{"text":"Invented","files":["made/up.txt"]},{"text":"","files":["a.txt"]}]}"#;

#[test]
fn a_summary_links_only_to_files_of_the_change() {
    let (tmp, repo, id) = changed("summary");
    let before = git_out(&tmp, &["status", "--porcelain"]);
    let s = summarize(&repo, &id, writer(&tmp, "summary", ANSWER)).unwrap();
    assert_eq!((s.title.as_str(), s.text.as_str(), s.points.len()), ("Add new", "Two files.", 1));
    assert_eq!(s.points[0].files, ["a.txt", "new.txt"]);
    assert_eq!((s.withheld, s.cut), (vec![".env".to_string()], vec![]));
    let sent = sent(&tmp).unwrap();
    assert!(sent.contains("### File `a.txt` (Modified)\n@@\n-one\n+two\n") && sent.contains("+fresh") && sent.contains("title, text and points in Turkish"), "{sent}");
    assert!(!sent.contains("TOKEN") && !sent.contains(".env"));
    assert_eq!(git_out(&tmp, &["status", "--porcelain"]), before);

    for body in ["echo '{}'", "exit 1", "echo no"] {
        assert!(summarize(&repo, &id, fake_agent("summary-bad", body)).is_err(), "{body}");
    }
    git(&tmp, &["config", "otto.ai", "false"]);
    assert!(summarize(&repo, &id, writer(&tmp, "summary-off", ANSWER)).unwrap_err().to_string().contains("turned off"));
    assert!(not_asked(&tmp));
    fs::remove_dir_all(&tmp).unwrap();
}

fn not_asked(tmp: &Path) -> bool {
    sent(tmp).is_none()
}

#[test]
fn ignored_files_alone_are_nothing_to_send_and_large_changes_are_cut() {
    let (tmp, repo, id) = changed("summary-large");
    fs::write(tmp.join(".ottoignore"), "*.txt\n.ottoignore\n").unwrap();
    assert!(summarize(&repo, &id, writer(&tmp, "summary-none", ANSWER)).unwrap_err().to_string().contains("no changes"));
    assert!(not_asked(&tmp));
    fs::remove_file(tmp.join(".ottoignore")).unwrap();
    for n in 0..9 {
        fs::write(tmp.join(format!("big{n}.md")), "a line of text\n".repeat(2_000)).unwrap();
    }
    let s = summarize(&repo, &id, writer(&tmp, "summary-large", ANSWER)).unwrap();
    assert_eq!(s.cut.iter().filter(|f| f.starts_with("big")).count(), 9);
    let sent = sent(&tmp).unwrap();
    assert!(sent.len() < 65_000 && sent.contains("### File `big8.md`"), "{}", sent.len());
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn a_pull_requests_text_is_about_what_goes_into_it() {
    let tmp = fresh_repo("pr-text");
    commit_file(&tmp, "a.txt", "one\n", "feat: init");
    git(&tmp, &["update-ref", "refs/remotes/origin/main", "HEAD"]);
    git(&tmp, &["switch", "-q", "-c", "work"]);
    commit_file(&tmp, "b.txt", "committed\n", "feat: add b");
    fs::write(tmp.join("c.txt"), "chosen\n").unwrap();
    fs::write(tmp.join("d.txt"), "left out\n").unwrap();
    fs::create_dir_all(tmp.join(".github")).unwrap();
    fs::write(tmp.join(".github/pull_request_template.md"), "## Why\n").unwrap();
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let write = |place, paths: &[&str], pick| {
        let draft = PullRequestDraft { place, base: "main".into(), title: "".into(), body: "".into(), paths: paths.iter().map(|p| p.to_string()).collect(), pick, signed: false, unfinished: false };
        let agent = writer(&tmp, "pr-text", r###"{"title":"Add b\nx","body":"## Why\nBecause"}"###);
        let text = repo.write_pull_request(draft, "origin".into(), agent, Default::default());
        (text, sent(&tmp).unwrap_or_default())
    };
    let (text, all) = write(PullRequestPlace::Current, &["c.txt"], None);
    let text = text.unwrap();
    assert_eq!((text.title.as_str(), text.body.as_str()), ("Add b", "## Why\nBecause"));
    assert!(all.contains("- feat: add b") && all.contains("+committed") && all.contains("+chosen") && !all.contains("left out"), "{all}");
    assert!(all.contains("<template>\n## Why\n</template>"));

    let new = |from_base| PullRequestPlace::NewBranch { name: "x".into(), from_base };
    let (_, all) = write(new(true), &["c.txt"], None);
    assert!(all.contains("+chosen") && !all.contains("+committed"));
    let (_, all) = write(new(true), &[], Some(git_out(&tmp, &["rev-parse", "HEAD"]).trim().into()));
    assert!(all.contains("+committed") && !all.contains("+chosen"));
    let (none, all) = write(new(true), &[], None);
    assert!(none.is_err() && all.is_empty());
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
#[ignore = "asks the real Claude"]
fn real_claude_summarizes() {
    let (tmp, repo, id) = changed("summary-real");
    let s = summarize(&repo, &id, AgentKind::Claude { setup: Default::default() }).unwrap();
    println!("{s:#?}");
    assert!(!s.points.is_empty());
    fs::remove_dir_all(&tmp).unwrap();
}
