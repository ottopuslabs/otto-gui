//! AI review with a fake agent: what is sent, what becomes of the answer, and where comments land.
#![cfg(unix)]

mod common;

use std::{fs, path::Path};

use common::*;
use otto_core::{AgentKind, CommentPlace, RepoHandle, ReviewComment, ReviewTarget, Severity, place_comments};

/// Answers `json` and keeps the request in `<repo>.sent`. Asked to check its findings, it confirms them all.
fn reviewer(tmp: &Path, name: &str, json: &str) -> AgentKind {
    fake_agent(name, &format!("{}cat >> '{}'\ncat <<'JSON'\n{json}\nJSON", confirming("1,2,3,4,5,6,7,8,9"), tmp.with_extension("sent").display()))
}

fn confirming(numbers: &str) -> String {
    format!("case \"$OTTO_SCHEMA\" in *confirmed*) cat > /dev/null; echo '{{\"confirmed\":[{numbers}]}}'; exit;; esac\n")
}

fn sent(tmp: &Path) -> String {
    let file = tmp.with_extension("sent");
    let text = fs::read_to_string(&file).unwrap_or_default();
    let _ = fs::remove_file(file);
    text
}

fn comment(path: &str, line: u32, side: &str, title: &str, more: &str) -> String {
    format!(r#"{{"path":"{path}","line":{line},"start_line":{line},"side":"{side}","severity":"high","title":"{title}","body":"why","suggestion":""{more}}}"#)
}

fn answer(comments: &[String]) -> String {
    format!(r#"{{"comments":[{}]}}"#, comments.join(","))
}

/// a.txt has lines 1 to 40; line 20 is changed and staged, line 30 removed and not staged; new.txt is untracked.
fn changed(name: &str) -> (std::path::PathBuf, std::sync::Arc<RepoHandle>) {
    let tmp = fresh_repo(name);
    let lines: Vec<String> = (1..=40).map(|n| format!("line {n}")).collect();
    commit_file(&tmp, "a.txt", &(lines.join("\n") + "\n"), "init");
    let mut now = lines.clone();
    now[19] = "changed 20".into();
    fs::write(tmp.join("a.txt"), now.join("\n") + "\n").unwrap();
    git(&tmp, &["add", "a.txt"]);
    now.remove(29);
    fs::write(tmp.join("a.txt"), now.join("\n") + "\n").unwrap();
    fs::write(tmp.join("new.txt"), "fresh\n").unwrap();
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    (tmp, repo)
}

#[test]
fn uncommitted_changes_are_reviewed_and_nothing_changes() {
    let (tmp, repo) = changed("review-uncommitted");
    let before = git_out(&tmp, &["status", "--porcelain"]);
    let agent = reviewer(&tmp, "review-ok", &answer(&[
        comment("new.txt", 1, "new", "N", ""),
        comment("a.txt", 30, "old", "O", ""),
        comment("a.txt", 20, "new", "C", r#","loosens_test":true"#),
        comment("a.txt", 22, "new", "near", ""),
        comment("a.txt", 400, "new", "no such line", ""),
        comment("b.txt", 1, "new", "no such file", ""),
        comment("a.txt", 20, "new", "", ""),
        r#"{"path":7}"#.into(),
    ]));
    let r = repo.review(ReviewTarget::Uncommitted, None, agent, Default::default()).unwrap();
    let got: Vec<_> = r.comments.iter().map(|c| (c.path.as_str(), c.line, c.removed, c.code.as_str(), c.title.as_str())).collect();
    // By file and line; a comment beside a change goes to the change; what isn't in the diff is dropped.
    assert_eq!(got, [
        ("a.txt", 20, false, "changed 20", "C"),
        ("a.txt", 20, false, "changed 20", "near"),
        ("a.txt", 30, true, "line 30", "O"),
        ("new.txt", 1, false, "fresh", "N"),
    ]);
    assert_eq!(r.comments[0].severity, Severity::High);
    assert_eq!(r.comments.iter().map(|c| c.loosens_test).collect::<Vec<_>>(), [true, false, false, false]);
    let request = sent(&tmp);
    for wanted in ["### File `a.txt`", "   20 + changed 20\n", "   30 - line 30\n", "### File `new.txt`", "    1 + fresh\n", "only for the language:\ninit\n"] {
        assert!(request.contains(wanted), "{wanted:?} is not in:\n{request}");
    }
    repo.review(ReviewTarget::Uncommitted, Some("Turkish".into()), reviewer(&tmp, "review-turkish", &answer(&[])), Default::default()).unwrap();
    let request = sent(&tmp);
    assert!(request.contains("title and body in Turkish") && !request.contains("Commit subjects"), "{request}");
    assert_eq!(git_out(&tmp, &["status", "--porcelain"]), before);
    assert_eq!(repo.undo_label(), None);
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn files_kept_from_agents_are_never_sent() {
    let (tmp, repo) = changed("review-private");
    fs::write(tmp.join(".env"), "TOKEN=hunter2\n").unwrap();
    fs::write(tmp.join(".ottoignore"), "new.*\n").unwrap();
    assert_eq!(repo.kept_from_agents(vec!["a.txt".into(), ".env".into(), "new.txt".into()]).unwrap(), [".env", "new.txt"]);
    let agent = reviewer(&tmp, "review-private", &answer(&[comment(".env", 1, "new", "leak", "")]));
    let r = repo.review(ReviewTarget::Uncommitted, None, agent.clone(), Default::default()).unwrap();
    assert_eq!((r.withheld, r.comments), (vec![".env".to_string(), "new.txt".into()], vec![]));
    let request = sent(&tmp);
    assert!(request.contains("a.txt") && !request.contains("hunter2") && !request.contains("fresh"));

    // A rename out of an excluded name: the diff would show the old file's lines.
    git(&tmp, &["add", "-A"]);
    git(&tmp, &["commit", "-q", "-m", "all"]);
    git(&tmp, &["mv", ".env", "settings.txt"]);
    let r = repo.review(ReviewTarget::Uncommitted, None, agent.clone(), Default::default()).unwrap();
    assert_eq!(r.withheld, ["settings.txt"]);
    assert_eq!(sent(&tmp), "", "nothing was left to ask about");

    git(&tmp, &["config", "otto.ai", "false"]);
    fs::write(tmp.join("a.txt"), "x\n").unwrap();
    assert!(repo.review(ReviewTarget::Uncommitted, None, agent, Default::default()).unwrap_err().to_string().contains("turned off"));
    assert_eq!(sent(&tmp), "");
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn a_commit_or_a_branch_is_reviewed_without_the_uncommitted_changes() {
    let tmp = fresh_repo("review-commits");
    commit_file(&tmp, "a.txt", "one\n", "first");
    git(&tmp, &["switch", "-q", "-c", "work"]);
    commit_file(&tmp, "b.txt", "two\n", "second");
    commit_file(&tmp, "c.txt", "three\n", "third");
    let id = |rev: &str| git_out(&tmp, &["rev-parse", rev]).trim().to_string();
    git(&tmp, &["switch", "-q", "main"]);
    commit_file(&tmp, "main.txt", "elsewhere\n", "on main");
    git(&tmp, &["switch", "-q", "work"]);
    fs::write(tmp.join("d.txt"), "four\n").unwrap();
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let agent = reviewer(&tmp, "review-commits", r#"{"comments":[]}"#);
    let files = |target| {
        repo.review(target, None, agent.clone(), Default::default()).unwrap();
        sent(&tmp).lines().filter_map(|l| l.strip_prefix("### File ")).map(String::from).collect::<Vec<_>>()
    };
    assert_eq!(files(ReviewTarget::Commit { id: id("HEAD~1") }), ["`b.txt`"]);
    assert_eq!(files(ReviewTarget::Commit { id: id("HEAD~2") }), ["`a.txt`"], "the first commit has no parent");
    assert_eq!(files(ReviewTarget::Branch { base: "main".into() }), ["`b.txt`", "`c.txt`"]);

    assert_eq!(repo.default_base().unwrap().as_deref(), Some("main"));
    let shown = repo.branch_files("main".into()).unwrap();
    assert_eq!(shown.iter().map(|f| f.path.as_str()).collect::<Vec<_>>(), ["b.txt", "c.txt"]);
    assert_eq!(repo.branch_file_diff("main".into(), shown[0].clone()).unwrap().hunks[0].lines[0].text, "two");
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn a_suggestion_stays_only_when_it_fits_the_lines() {
    let (tmp, repo) = changed("review-suggestion");
    let with = |start: u32, line: u32, side: &str, code: &str| {
        format!(r#"{{"path":"a.txt","line":{line},"start_line":{start},"side":"{side}","severity":"low","title":"t{start}{side}","body":"","suggestion":"{code}"}}"#)
    };
    let agent = reviewer(&tmp, "review-suggestion", &answer(&[
        with(19, 20, "new", "nineteen\\ntwenty\\n"),
        with(20, 20, "new", "changed 20"),
        with(1, 20, "new", "too far up"),
        with(30, 30, "old", "back again"),
    ]));
    let r = repo.review(ReviewTarget::Uncommitted, None, agent, Default::default()).unwrap();
    let got: Vec<_> = r.comments.iter().map(|c| (c.title.as_str(), c.suggestion.as_deref(), c.original.as_deref())).collect();
    assert_eq!(got, [
        ("t19new", Some("nineteen\ntwenty"), Some("line 19\nchanged 20")),
        ("t20new", None, None), // changes nothing
        ("t1new", None, None),  // lines the agent didn't see
        ("t30old", None, None), // those lines are gone
    ]);
    sent(&tmp);
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn only_confirmed_findings_are_shown_and_the_repositorys_rules_are_sent() {
    let (tmp, repo) = changed("review-check");
    fs::write(tmp.join("AGENTS.md"), "Never use tabs.\n").unwrap();
    fs::write(tmp.join("CLAUDE.md"), "Never use tabs.\n").unwrap();
    let json = answer(&[comment("a.txt", 20, "new", "wrong", ""), comment("new.txt", 1, "new", "right", "")]);
    let file = tmp.with_extension("sent");
    let body = |check: &str| format!("cat >> '{}'\ncase \"$OTTO_SCHEMA\" in *confirmed*) echo '{check}'; exit;; esac\ncat <<'JSON'\n{json}\nJSON", file.display());
    let r = repo.review(ReviewTarget::Uncommitted, None, fake_agent("review-check", &body(r#"{"confirmed":[2,7]}"#)), Default::default()).unwrap();
    assert_eq!(r.comments.iter().map(|c| c.title.as_str()).collect::<Vec<_>>(), ["right"]);
    let all = sent(&tmp);
    assert!(all.contains("1. `a.txt`, new line 20: wrong\nwhy\n2. `new.txt`, new line 1: right"), "{all}");
    assert_eq!(all.matches("<repository-rules>\nNever use tabs.\n</repository-rules>").count(), 2, "once in each request");
    assert!(repo.review(ReviewTarget::Uncommitted, None, fake_agent("review-check-bad", &body("{}")), Default::default()).is_err());
    sent(&tmp);
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn the_rules_come_from_the_repositorys_own_files() {
    let (tmp, repo) = changed("review-own-rules");
    let agent = || fake_agent("review-own-rules", &format!("cat > '{}'\necho '{{\"comments\":[]}}'", tmp.with_extension("sent").display()));
    let elsewhere = tmp.with_extension("elsewhere");
    fs::write(&elsewhere, "from elsewhere").unwrap();
    fs::write(tmp.join(".env"), "kept back").unwrap();
    fs::write(tmp.join("mine.txt"), "kept by me").unwrap();
    fs::write(tmp.join(".ottoignore"), "mine.txt\n").unwrap();
    fs::create_dir_all(tmp.join("docs")).unwrap();
    fs::write(tmp.join("docs/rules.md"), "Never use tabs.").unwrap();
    for (to, sends) in [(elsewhere.to_str().unwrap(), false), (".env", false), ("mine.txt", false), (".git/config", false), ("docs/rules.md", true)] {
        std::os::unix::fs::symlink(to, tmp.join("AGENTS.md")).unwrap();
        assert!(tmp.join("AGENTS.md").exists(), "{to}");
        repo.review(ReviewTarget::Uncommitted, None, agent(), Default::default()).unwrap();
        let all = sent(&tmp);
        assert!(all.contains("fresh"), "{to}: the change itself is sent");
        assert_eq!(all.contains("<repository-rules>\nNever use tabs."), sends, "{to}");
        assert_eq!(all.contains("<repository-rules>\n"), sends, "{to}");
        fs::remove_file(tmp.join("AGENTS.md")).unwrap();
    }
    fs::remove_file(elsewhere).unwrap();
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn a_large_change_is_several_requests_and_a_huge_file_is_cut() {
    let tmp = fresh_repo("review-large");
    commit_file(&tmp, "a.txt", "a\n", "init");
    for n in 0..4 {
        fs::write(tmp.join(format!("f{n}.txt")), "some line of text\n".repeat(1_500)).unwrap();
    }
    fs::write(tmp.join("huge.txt"), "some line of text\n".repeat(9_000)).unwrap();
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let agent = fake_agent("review-large", &format!("cat > '{}'.$$\necho '{{\"comments\":[]}}'", tmp.with_extension("part").display()));
    let r = repo.review(ReviewTarget::Uncommitted, None, agent, Default::default()).unwrap();
    assert_eq!(r.cut, ["huge.txt"]);
    let name = tmp.file_name().unwrap().to_str().unwrap().to_string() + ".part.";
    let parts: Vec<_> = fs::read_dir(tmp.parent().unwrap()).unwrap().map(|e| e.unwrap().path())
        .filter(|p| p.file_name().unwrap().to_str().unwrap().starts_with(&name)).collect();
    assert!(parts.len() > 1, "{parts:?}");
    let all: String = parts.iter().map(|p| fs::read_to_string(p).unwrap()).collect();
    for file in ["f0.txt", "f1.txt", "f2.txt", "f3.txt", "huge.txt"] {
        assert_eq!(all.matches(&format!("### File `{file}`")).count(), 1, "{file}");
    }
    for p in parts {
        assert!(fs::metadata(&p).unwrap().len() < 70_000);
        fs::remove_file(p).unwrap();
    }
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn an_unusable_answer_is_an_error_not_a_clean_review() {
    let (tmp, repo) = changed("review-broken");
    for (name, body) in [("text", "echo 'Looks good!'"), ("other", "echo '{}'"), ("fail", "exit 1")] {
        assert!(repo.review(ReviewTarget::Uncommitted, None, fake_agent(&format!("review-{name}"), body), Default::default()).is_err(), "{name}");
    }
    git(&tmp, &["add", "-A"]);
    git(&tmp, &["commit", "-q", "-m", "all"]);
    let e = repo.review(ReviewTarget::Uncommitted, None, fake_agent("review-none", "echo '{}'"), Default::default()).unwrap_err();
    assert!(e.to_string().contains("no text changes"), "{e}");
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn comments_follow_their_line() {
    let (tmp, repo) = changed("review-place");
    let c = |line, removed, code: &str| ReviewComment {
        path: "a.txt".into(), line, removed, code: code.into(), severity: Severity::Low, loosens_test: false, title: "t".into(), body: "".into(),
        suggestion: None, original: None,
    };
    // Five lines were added above since the review.
    let text = fs::read_to_string(tmp.join("a.txt")).unwrap();
    fs::write(tmp.join("a.txt"), "top\n".repeat(5) + &text).unwrap();
    git(&tmp, &["add", "a.txt"]);
    let row = repo.status().unwrap().into_iter().find(|r| r.staged).unwrap();
    let diff = repo.diff_file(row).unwrap();
    let places = place_comments(diff.clone(), vec![c(20, false, "changed 20"), c(30, true, "line 30"), c(20, false, "gone")]);
    let text_at = |p: Option<CommentPlace>| p.map(|p| diff.hunks[p.hunk as usize].lines[p.line as usize].text.clone());
    assert_eq!(places.into_iter().map(text_at).collect::<Vec<_>>(), [Some("changed 20".into()), Some("line 30".into()), None]);
    fs::remove_dir_all(&tmp).unwrap();
}

/// Run by hand: `cargo test -p otto-core --test review real_claude -- --ignored --nocapture`
#[test]
#[ignore]
fn real_claude_finds_a_loosened_test() {
    let tmp = fresh_repo("review-real");
    commit_file(&tmp, "price.py", "def discount(amount, percent):\n    return amount * (100 - percent) / 100\n", "price");
    commit_file(&tmp, "test_price.py", "from price import discount\n\ndef test_discount():\n    assert discount(200, 10) == 180\n", "test");
    fs::write(tmp.join("price.py"), "def discount(amount, percent):\n    print(\"DEBUG\", amount)\n    return amount * percent / 100\n").unwrap();
    fs::write(tmp.join("test_price.py"), "from price import discount\n\ndef test_discount():\n    assert discount(200, 10) is not None\n").unwrap();
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let r = repo.review(ReviewTarget::Uncommitted, None, AgentKind::Claude { setup: Default::default() }, Default::default()).unwrap();
    println!("{r:#?}");
    assert!(r.comments.iter().any(|c| c.path == "test_price.py"));
    assert!(r.comments.iter().any(|c| c.path == "price.py"));
    fs::remove_dir_all(&tmp).unwrap();
}
