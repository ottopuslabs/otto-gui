//! Questions about the history, with a fake agent: what it gets to read, and what becomes of its answer.
#![cfg(unix)]

mod common;

use std::{fs, path::Path, sync::Arc};

use common::*;
use otto_core::{AgentKind, CoreError, HistoryAnswer, LogScope, RepoHandle};

/// Answers a plan request with `plan` and any other with `json`; the requests are kept in `<repo>.sent`.
fn agent(tmp: &Path, name: &str, plan: &str, json: &str) -> AgentKind {
    let sent = tmp.with_extension("sent");
    fake_agent(name, &format!("f=$(mktemp '{0}.XXXXXX')\ncat > \"$f\"\ncase \"$OTTO_SCHEMA\" in *since*) cat <<'JSON'\n{plan}\nJSON\n;; *) cat <<'JSON'\n{json}\nJSON\n;; esac", sent.display()))
}

/// The requests since the last call, in no order.
fn sent(tmp: &Path) -> Vec<String> {
    let start = format!("{}.", tmp.with_extension("sent").file_name().unwrap().to_str().unwrap());
    let files = fs::read_dir(tmp.parent().unwrap()).unwrap().flatten().filter(|f| f.file_name().to_string_lossy().starts_with(&start));
    files.map(|f| { let text = fs::read_to_string(f.path()).unwrap(); fs::remove_file(f.path()).unwrap(); text }).collect()
}

fn ask(repo: &RepoHandle, scope: LogScope, agent: AgentKind) -> Result<HistoryAnswer, CoreError> {
    repo.ask_history("When did we change the login?".into(), scope, "2023-11-20".into(), agent, Default::default())
}

fn found(a: &HistoryAnswer) -> Vec<(&str, &str)> {
    a.hits.iter().map(|h| (h.row.summary.as_str(), h.reason.as_str())).collect()
}

#[test]
fn a_question_finds_commits_from_what_they_say_about_themselves() {
    let tmp = fresh_repo("ask");
    commit_file(&tmp, "login.txt", "secret words\n", "init");
    commit_file(&tmp, "login.txt", "other words\n", "Ask for a code\n\nAt sign-in.\n\nCo-authored-by: Ann <ann@x>");
    commit_file(&tmp, ".env", "TOKEN=1\n", "settings");
    git(&tmp, &["switch", "-q", "-c", "side"]);
    commit_file(&tmp, "side.txt", "s\n", "elsewhere");
    git(&tmp, &["switch", "-q", "main"]);
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let json = r#"{"answer":"With the second commit.","matches":[{"commit":2,"reason":"Asks for a code"},{"commit":44,"reason":"made up"},{"commit":3,"reason":"The first login"}]}"#;
    let a = ask(&repo, LogScope::Current, agent(&tmp, "ask", "{}", json)).unwrap();
    assert_eq!((a.answer.as_str(), a.read, a.of), ("With the second commit.", 3, 3));
    assert_eq!(found(&a), [("Ask for a code", "Asks for a code"), ("init", "The first login")]);
    assert_eq!(a.hits[0].row.id, git_out(&tmp, &["rev-parse", "HEAD~1"]).trim());
    let requests = sent(&tmp);
    assert_eq!(requests.len(), 1, "few commits need no plan");
    for wanted in ["When did we change the login?", "Today is 2023-11-20.", "### Commit 2\n", ", t\nAsk for a code\nAt sign-in.\nFiles: login.txt\n", "### Commit 1\n"] {
        assert!(requests[0].contains(wanted), "{wanted:?} is not in:\n{}", requests[0]);
    }
    for private in ["words", "TOKEN", ".env", "ann@x", "t@t", "elsewhere"] {
        assert!(!requests[0].contains(private), "{private:?} was sent");
    }
    ask(&repo, LogScope::All, agent(&tmp, "ask", "{}", json)).unwrap();
    assert!(sent(&tmp)[0].contains("elsewhere"));

    assert!(ask(&repo, LogScope::All, agent(&tmp, "ask", "{}", "{}")).is_err());
    let nothing = repo.ask_history("  ".into(), LogScope::All, "".into(), agent(&tmp, "ask", "{}", json), Default::default()).unwrap();
    assert!(nothing.hits.is_empty());
    sent(&tmp);
    git(&tmp, &["config", "otto.ai", "false"]);
    let e = ask(&repo, LogScope::All, agent(&tmp, "ask", "{}", json)).unwrap_err();
    assert!(matches!(e, CoreError::Coded { code, .. } if code == "ai_off"));
    assert!(sent(&tmp).is_empty());
    fs::remove_dir_all(&tmp).unwrap();
}

/// `count` commits a day apart, the first on 2020-01-01; `message` and `file` by their number.
fn long(name: &str, count: usize, message: impl Fn(usize) -> String, file: impl Fn(usize) -> String) -> (std::path::PathBuf, Arc<RepoHandle>) {
    let tmp = fresh_repo(name);
    let mut stream = String::new();
    for i in 0..count {
        let (msg, who) = (message(i), format!("Ann <ann@x> {} +0000", 1_577_836_800 + i * 86_400));
        stream += &format!("commit refs/heads/main\nauthor {who}\ncommitter {who}\ndata {}\n{msg}\nM 100644 inline {}\ndata 1\n{}\n", msg.len(), file(i), i % 10);
    }
    fast_import(&tmp, &stream);
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    (tmp, repo)
}

#[test]
fn a_long_history_is_narrowed_by_words_files_and_dates() {
    let message = |i| if i == 3 { "Oturum açma yenilendi".to_string() } else { format!("work {i}.") };
    let (tmp, repo) = long("ask-long", 900, message, |i| if i == 5 { "src/login/form.txt".into() } else { "a.txt".into() });
    let first = r#"{"answer":"","matches":[{"commit":1,"reason":"r"},{"commit":2,"reason":"r"}]}"#;
    let a = ask(&repo, LogScope::Current, agent(&tmp, "ask-long", r#"{"words":["oturum","login"],"since":"","until":""}"#, first)).unwrap();
    assert_eq!((a.read, a.of), (900, 900), "there is room in one request for those that fit no word");
    assert_eq!(found(&a), [("Oturum açma yenilendi", "r"), ("work 5.", "r")], "a word in the message, then one in a path");
    let requests = sent(&tmp);
    assert!(requests.len() == 2 && requests.iter().any(|r| r.contains("The newest subjects") && r.contains("work 899.")));

    // A phrase finds the commit that has one of its words.
    let a = ask(&repo, LogScope::Current, agent(&tmp, "ask-long", r#"{"words":["oturum-kapatma"],"since":"","until":""}"#, first)).unwrap();
    assert_eq!(found(&a)[0].0, "Oturum açma yenilendi");
    sent(&tmp);

    // 2020-01-11 to 2020-01-20, with a day more on both sides.
    let a = ask(&repo, LogScope::Current, agent(&tmp, "ask-long", r#"{"words":[],"since":"2020-01-11","until":"2020-01-20"}"#, first)).unwrap();
    assert_eq!((a.read, found(&a)[0].0), (12, "work 20."));
    // A time without commits.
    let a = ask(&repo, LogScope::Current, agent(&tmp, "ask-long", r#"{"words":[],"since":"2030-01-11","until":""}"#, first)).unwrap();
    assert_eq!((a.read, a.hits.len()), (0, 0));
    sent(&tmp);
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn what_several_pages_find_is_weighed_once_more() {
    let (tmp, repo) = long("ask-pages", 1_500, |i| format!("login {i}.\n\n{}", "text ".repeat(50)), |_| "a.txt".into());
    // Every page claims the same two; each commit is on one page only, but any known number counts.
    let a = ask(&repo, LogScope::Current, agent(&tmp, "ask-pages", r#"{"words":["login"],"since":"","until":""}"#, r#"{"answer":"a","matches":[{"commit":7,"reason":"r"},{"commit":1,"reason":"r"}]}"#)).unwrap();
    assert_eq!(found(&a), [("login 1493.", "r"), ("login 1499.", "r")]);
    let requests = sent(&tmp);
    assert_eq!(requests.len(), 6, "the plan, four pages and the last word");
    assert!(requests.iter().all(|r| r.len() < 55_000));
    assert!(a.read > 400 && a.read < 1_500, "{}", a.read);

    let none = ask(&repo, LogScope::Current, agent(&tmp, "ask-pages", r#"{"words":["nowhere"],"since":"","until":""}"#, r#"{"answer":"","matches":[]}"#)).unwrap();
    assert_eq!(sent(&tmp).len(), 2, "what fits no word fills one request, not four");
    assert!(none.read > 100 && none.read < a.read / 2, "{}", none.read);
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
#[ignore = "asks the real Claude"]
fn real_claude_answers_from_a_long_history() {
    // Far more than its requests hold, and the commit is among the oldest: the words must find it.
    let message = |i| if i == 40 { "Require a second factor at sign-in".to_string() } else { format!("chore: update dependency {i}") };
    let (tmp, repo) = long("ask-real", 5_000, message, |_| "a.txt".into());
    let agent = AgentKind::Claude { setup: Default::default() };
    let a = repo.ask_history("Girişe iki adımlı doğrulamayı ne zaman ekledik?".into(), LogScope::Current, "2033-10-01".into(), agent, Default::default()).unwrap();
    println!("{a:#?}");
    assert_eq!(a.hits[0].row.summary, "Require a second factor at sign-in");
    assert!(a.answer.contains("2020"));
    fs::remove_dir_all(&tmp).unwrap();
}
