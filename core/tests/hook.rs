//! A hook that stops a commit, and its explanation by a fake agent: what is sent, and what becomes of the answer.
#![cfg(unix)]

mod common;

use std::{fs, os::unix::fs::PermissionsExt, path::Path};

use common::*;
use otto_core::{AgentKind, CoreError, HookExplanation, RepoHandle};

fn hook(tmp: &Path, name: &str, body: &str) {
    let hook = tmp.join(".git/hooks").join(name);
    fs::create_dir_all(hook.parent().unwrap()).unwrap();
    fs::write(&hook, format!("#!/bin/sh\n{body}\n")).unwrap();
    fs::set_permissions(&hook, fs::Permissions::from_mode(0o755)).unwrap();
}

fn stage(tmp: &Path, file: &str, text: &str) {
    fs::create_dir_all(tmp.join(file).parent().unwrap()).unwrap();
    fs::write(tmp.join(file), text).unwrap();
    git(tmp, &["add", "-f", "--", file]);
}

fn open(tmp: &Path) -> std::sync::Arc<RepoHandle> {
    RepoHandle::open(tmp.display().to_string()).unwrap()
}

fn stopped(result: Result<(), CoreError>) -> (String, String) {
    match result.unwrap_err() {
        CoreError::Hook { hook, msg } => (hook, msg),
        e => panic!("not a hook's: {e:?}"),
    }
}

fn explain(tmp: &Path, repo: &RepoHandle, hook: &str, output: &str, answer: &str) -> (Result<HookExplanation, CoreError>, Option<String>) {
    let sent = tmp.with_extension("sent");
    let _ = fs::remove_file(&sent);
    let name = tmp.file_name().unwrap().to_str().unwrap();
    let agent: AgentKind = fake_agent(name, &format!("cat > '{}'\ncat <<'JSON'\n{answer}\nJSON", sent.display()));
    let result = repo.explain_hook(hook.into(), output.into(), "Turkish".into(), agent, Default::default());
    (result, fs::read_to_string(sent).ok())
}

const OK: &str = r#"{"text":"Why.","steps":[]}"#;

#[test]
fn a_hook_finds_its_files_by_pattern() {
    let tmp = fresh_repo("hook-pattern");
    let repo = open(&tmp);
    stage(&tmp, "src/a.ts", "console.log(1)\n");
    hook(&tmp, "pre-commit", "test -z \"$(git diff --cached --name-only -- '*.ts')\" || { echo 'no logs'; exit 1; }");
    assert_eq!(stopped(repo.commit("One".into(), false)), ("pre-commit".into(), "no logs".into()));
}

#[test]
fn a_hook_that_stops_a_commit_is_named() {
    let tmp = fresh_repo("hook-named");
    let repo = open(&tmp);
    stage(&tmp, "a.txt", "a\n");
    // Git itself runs in the hook and fails there too, which is not what stops the commit.
    hook(&tmp, "pre-commit", "git rev-parse -q --verify nothing; printf '\\033[31mlint\\033[0m failed\\n'; exit 3");
    assert_eq!(stopped(repo.commit("One".into(), false)), ("pre-commit".into(), "lint failed".into()));
    hook(&tmp, "pre-commit", "git rev-parse -q --verify nothing; exit 0");
    hook(&tmp, "commit-msg", "echo 'needs a ticket' >&2; exit 1");
    assert_eq!(stopped(repo.commit("One".into(), false)), ("commit-msg".into(), "needs a ticket".into()));

    let (_, sent) = explain(&tmp, &repo, "commit-msg", "needs a ticket", OK);
    assert!(sent.unwrap().contains("<message>\nOne\n</message>"));

    // A hook that runs after the commit doesn't stop it, and git's own failures stay git's.
    fs::remove_file(tmp.join(".git/hooks/commit-msg")).unwrap();
    hook(&tmp, "post-commit", "exit 1");
    repo.commit("One".into(), false).unwrap();
    assert!(matches!(repo.commit("Two".into(), false), Err(CoreError::Git { .. })), "nothing to commit");
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn a_hook_that_stops_a_merge_or_a_cherry_pick_is_named() {
    // Git runs no pre-commit when a rebase goes on.
    for pick in [false, true] {
        let tmp = fresh_repo(&format!("hook-merge-{pick}"));
        commit_file(&tmp, "f", "1\n", "base");
        git(&tmp, &["switch", "-q", "-c", "other"]);
        commit_file(&tmp, "f", "2\n", "theirs");
        git(&tmp, &["switch", "-q", "main"]);
        commit_file(&tmp, "f", "3\n", "ours");
        let repo = open(&tmp);
        if pick { repo.cherry_pick(vec![git_out(&tmp, &["rev-parse", "other"]).trim().into()]).unwrap() } else { repo.merge("other".into()).unwrap() }
        repo.resolve_regions("f".into(), vec!["both\n".into()]).unwrap();
        hook(&tmp, "pre-commit", "echo no >&2; exit 1");
        let (name, said) = stopped(repo.continue_operation());
        assert!(name == "pre-commit" && said.contains("no"), "{pick}: {name}, {said}");
        fs::remove_dir_all(&tmp).unwrap();
    }
}

#[test]
fn the_agent_gets_the_output_and_only_the_diffs_it_names() {
    let tmp = fresh_repo("hook-sent");
    commit_file(&tmp, "old.ts", "x\n", "init");
    stage(&tmp, "packages/web/src/a.ts", "let a = 1\nlet b = 2\n");
    stage(&tmp, "other.ts", "unnamed\n");
    stage(&tmp, "my notes.md", "spaced\n");
    stage(&tmp, "secrets/x.txt", "hidden\n"); // staged, but the hook doesn't speak of it
    let before = git_out(&tmp, &["status", "--porcelain"]);
    let repo = open(&tmp);
    let output = format!("{}/packages/web/src/a.ts\n  2:5  error  'b' is never used\nsrc/a.ts:2:5 again\nmy notes.md: too short\nmissing props.key", tmp.display());
    let (result, sent) = explain(&tmp, &repo, "pre-commit", &output, r#"{"text":" Unused. ","steps":[
        {"text":"Delete b","file":"src/a.ts","line":2,"command":""},
        {"text":"Or fix all","file":"","line":7,"command":"npm run lint -- --fix"},
        {"text":"Old","file":"./old.ts","line":99,"command":"a\nb"},
        {"text":"Elsewhere","file":"../../etc/passwd","line":1,"command":"git commit --no-verify"},
        {"text":"","file":"old.ts","line":1,"command":""}]}"#);
    let e = result.unwrap();
    let steps: Vec<_> = e.steps.iter().map(|s| (s.text.as_str(), s.path.as_deref(), s.line, s.command.as_deref())).collect();
    assert_eq!(steps, [
        ("Delete b", Some("packages/web/src/a.ts"), Some(2), None),
        ("Or fix all", None, None, Some("npm run lint -- --fix")),
        ("Old", Some("old.ts"), None, None),
        ("Elsewhere", None, None, None),
    ]);
    assert_eq!((e.text.as_str(), e.withheld), ("Unused.", vec![]));
    let sent = sent.unwrap();
    assert!(sent.contains("never used") && sent.contains("props.key") && sent.contains("+let b = 2") && sent.contains("+spaced") && sent.contains("- other.ts\n") && sent.contains("in Turkish"), "{sent}");
    assert!(!sent.contains("+unnamed") && !sent.contains("hidden") && !sent.contains("secrets/"), "{sent}");
    assert!(!sent.contains("<message>"));
    assert_eq!(git_out(&tmp, &["status", "--porcelain"]), before);

    assert!(explain(&tmp, &repo, "pre-commit", "x", r#"{"text":"","steps":[]}"#).0.is_err());
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn what_a_hook_says_about_ignored_files_is_not_sent() {
    let tmp = fresh_repo("hook-secret");
    commit_file(&tmp, ".ottoignore", "/app/private/\n", "init");
    stage(&tmp, "a.txt", "a\n");
    fs::write(tmp.join(".env"), "TOKEN=1\n").unwrap();
    fs::create_dir_all(tmp.join("app/private")).unwrap();
    fs::write(tmp.join("app/private/p.txt"), "p\n").unwrap();
    git(&tmp, &["add", "app"]);
    git(&tmp, &["commit", "-q", "-m", "private", "--", "app"]);
    let repo = open(&tmp);
    let (result, sent) = explain(&tmp, &repo, "pre-commit", "injecting env from .env\nprivate/p.txt\n  1:1 leaked\na.txt: bad\n  detail", OK);
    assert_eq!(result.unwrap().withheld, [".env", "app/private/p.txt"]);
    let sent = sent.unwrap();
    assert!(sent.contains("a.txt: bad\n  detail") && sent.contains("+a\n"), "{sent}");
    assert!(!sent.contains(".env") && !sent.contains("private") && !sent.contains("leaked"), "{sent}");

    // In a file of this very commit, the hook may have quoted it anywhere.
    stage(&tmp, ".env", "TOKEN=1\n");
    let (result, sent) = explain(&tmp, &repo, "pre-commit", "Secret: TOKEN=1\nFile: .env", OK);
    assert!(matches!(result, Err(CoreError::Coded { code, .. }) if code == "ai_excluded") && sent.is_none());

    git(&tmp, &["config", "otto.ai", "false"]);
    let (result, sent) = explain(&tmp, &repo, "pre-commit", "a.txt: bad", OK);
    assert!(matches!(result, Err(CoreError::Coded { code, .. }) if code == "ai_off") && sent.is_none());
    fs::remove_dir_all(&tmp).unwrap();
}

/// With the Claude Code that is signed in here: `cargo test -p otto-core --test hook real_claude -- --ignored --nocapture`
#[test]
#[ignore = "calls a real model"]
fn real_claude_explains_a_hook() {
    let tmp = fresh_repo("hook-claude");
    let repo = open(&tmp);
    stage(&tmp, "src/cart.js", "export function total(items) {\n  console.log(items)\n  return items.length\n}\n");
    hook(&tmp, "pre-commit", "echo 'src/cart.js'; echo '  2:3  error  Unexpected console statement  no-console'; echo; echo '✖ 1 problem (1 error, 0 warnings)'; exit 1");
    let (name, said) = stopped(repo.commit("Add total".into(), false));
    let e = repo.explain_hook(name, said, "Turkish".into(), AgentKind::Claude { setup: Default::default() }, Default::default()).unwrap();
    println!("{e:#?}");
    assert!(e.steps.iter().any(|s| s.path.as_deref() == Some("src/cart.js") && s.line == Some(2)));
    fs::remove_dir_all(&tmp).unwrap();
}
