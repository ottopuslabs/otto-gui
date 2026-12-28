//! Release notes with a fake agent: which commits are sent, and what becomes of the answer.
#![cfg(unix)]

mod common;

use std::{fs, path::{Path, PathBuf}, sync::Arc};

use common::*;
use otto_core::{AgentKind, CoreError, ReleaseNotes, RepoHandle};

fn writer(tmp: &Path, name: &str, json: &str) -> AgentKind {
    fake_agent(name, &format!("cat >> '{}'\ncat <<'JSON'\n{json}\nJSON", tmp.with_extension("sent").display()))
}

fn sent(tmp: &Path) -> String {
    let file = tmp.with_extension("sent");
    let text = fs::read_to_string(&file).unwrap_or_default();
    let _ = fs::remove_file(file);
    text
}

fn is(e: &CoreError, wanted: &str) -> bool {
    matches!(e, CoreError::Coded { code, .. } if code == wanted)
}

const LOG: &str = "# Changelog\n\nAll of it.\n\n## 1.0.0\n\n### New\n\n- Carts ([#1](https://x/issues/1))\n";

/// 1.0.0 with a changelog; since then a feature with a private file, a refactoring and a fix.
fn released(name: &str) -> (PathBuf, Arc<RepoHandle>) {
    let tmp = fresh_repo(name);
    commit_file(&tmp, "CHANGELOG.md", LOG, "feat: carts (#1)");
    git(&tmp, &["tag", "v1.0.0"]);
    commit_file(&tmp, "a.txt", "code of a\n", "feat: wish lists (#12)\n\nKeeps them for a year.\n\nCo-authored-by: Ann <ann@x>");
    commit_file(&tmp, "b.txt", "code of b\n", "refactor: tidy");
    commit_file(&tmp, "c.txt", "code of c\n", "fix: totals");
    git(&tmp, &["tag", "v1.1.0"]);
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    (tmp, repo)
}

const ANSWER: &str = r##"{"sections":[
    {"title":"New","items":[{"text":"- Wish lists,\n kept for a year","commits":[1],"refs":["#12","#99"]}]},
    {"title":"Fixed","items":[{"text":"Totals add up","commits":[3],"refs":[]},{"text":"","commits":[2],"refs":[]}]}]}"##;

fn draft(repo: &RepoHandle, agent: AgentKind) -> Result<ReleaseNotes, CoreError> {
    repo.draft_release_notes(Some("refs/tags/v1.0.0".into()), "refs/tags/v1.1.0".into(), agent, Default::default())
}

#[test]
fn notes_follow_the_changelog_and_name_their_commits() {
    let (tmp, repo) = released("notes");
    let notes = draft(&repo, writer(&tmp, "notes", ANSWER)).unwrap();
    assert_eq!(notes.markdown, "## 1.1.0\n\n### New\n\n- Wish lists, kept for a year ([#12](https://x/issues/12))\n\n### Fixed\n\n- Totals add up\n");
    let subjects: Vec<_> = notes.notes.iter().flat_map(|n| &n.commits).map(|c| c.subject.as_str()).collect();
    assert_eq!(subjects, ["feat: wish lists (#12)", "fix: totals"]);
    assert_eq!(notes.left_out.iter().map(|c| c.subject.as_str()).collect::<Vec<_>>(), ["refactor: tidy"]);
    assert_eq!((notes.unread, notes.has_changelog), (0, true));
    let request = sent(&tmp);
    for wanted in ["### Commit 1\nfeat: wish lists (#12)\nKeeps them for a year.\n", "### Commit 3\nfix: totals\n", "<example>\n### New\n\n- Carts"] {
        assert!(request.contains(wanted), "{wanted:?} is not in:\n{request}");
    }
    for private in ["code of", "a.txt", "ann@x", "feat: carts"] {
        assert!(!request.contains(private), "{private:?} was sent");
    }
    assert_eq!((git_out(&tmp, &["status", "--porcelain"]).as_str(), repo.undo_label()), ("", None));

    // An example that is kept from agents still shapes what Otto writes itself.
    fs::write(tmp.join(".ottoignore"), "CHANGELOG.md\n").unwrap();
    assert!(draft(&repo, writer(&tmp, "notes", ANSWER)).unwrap().markdown.contains("(https://x/issues/12)"));
    assert!(!sent(&tmp).contains("Carts"));
    git(&tmp, &["config", "otto.ai", "false"]);
    assert!(is(&draft(&repo, writer(&tmp, "notes", ANSWER)).unwrap_err(), "ai_off"));
    assert_eq!(sent(&tmp), "");
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn an_answer_without_real_commits_is_asked_for_again_and_refused() {
    let (tmp, repo) = released("notes-bad");
    for bad in [r#"{"sections":[{"title":"New","items":[{"text":"Made up","commits":[9],"refs":[]}]}]}"#, r#"{"sections":[]}"#, "{}"] {
        assert!(is(&draft(&repo, writer(&tmp, "notes-bad", bad)).unwrap_err(), "proposal_unusable"), "{bad}");
        assert!(sent(&tmp).contains("Your last answer can't be used"));
    }
    let none = repo.draft_release_notes(Some("refs/tags/v1.1.0".into()), "refs/heads/main".into(), writer(&tmp, "notes-bad", ANSWER), Default::default());
    assert!(is(&none.unwrap_err(), "notes_no_commits"));
    assert_eq!(sent(&tmp), "");
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn without_a_changelog_there_is_a_plain_one_to_copy() {
    let (tmp, repo) = released("notes-plain");
    fs::remove_file(tmp.join("CHANGELOG.md")).unwrap();
    let fix = git_out(&tmp, &["rev-parse", "--short=7", "HEAD"]);
    let notes = repo.draft_release_notes(Some("refs/tags/v1.0.0".into()), "refs/heads/main".into(), writer(&tmp, "notes-plain", ANSWER), Default::default()).unwrap();
    assert_eq!(notes.markdown, format!("## Unreleased\n\n### New\n\n- Wish lists, kept for a year (#12)\n\n### Fixed\n\n- Totals add up ({})\n", fix.trim()));
    assert!(!notes.has_changelog);
    assert!(is(&repo.insert_release_notes(notes.markdown).unwrap_err(), "notes_no_changelog"));
    // All of the history, without a release to start from.
    let first = r#"{"sections":[{"title":"","items":[{"text":"Carts","commits":[1],"refs":[]}]}]}"#;
    let notes = repo.draft_release_notes(None, "refs/tags/v1.1.0".into(), writer(&tmp, "notes-plain", first), Default::default()).unwrap();
    assert_eq!((notes.notes[0].commits[0].subject.as_str(), notes.left_out.len()), ("feat: carts (#1)", 3));
    sent(&tmp);
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn notes_go_above_the_latest_release_and_undo_takes_them_out() {
    let (tmp, repo) = released("notes-insert");
    let file = tmp.join("CHANGELOG.md");
    let with_soon = LOG.replace("## 1.0.0", "## Unreleased\n\n- soon\n\n## 1.0.0");
    fs::write(&file, &with_soon).unwrap();
    fs::write(tmp.join("a.txt"), "mine\n").unwrap();
    repo.insert_release_notes("## 1.1.0\n\n- new\n".into()).unwrap();
    assert_eq!(fs::read_to_string(&file).unwrap(), with_soon.replace("## 1.0.0", "## 1.1.0\n\n- new\n\n## 1.0.0"));
    assert_eq!(git_out(&tmp, &["diff", "--cached", "--name-only"]), "");
    for there in ["## v1.1.0 (today)\n\n- again", "## [Unreleased]\n\n- x"] {
        assert!(is(&repo.insert_release_notes(there.into()).unwrap_err(), "notes_exist"), "{there}");
    }
    assert_eq!(repo.undo().unwrap(), "Insert Release Notes");
    assert_eq!((fs::read_to_string(&file).unwrap(), fs::read_to_string(tmp.join("a.txt")).unwrap()), (with_soon, "mine\n".into()));

    fs::write(&file, "# Log\r\n\r\n## 1.0.0\r\n\r\n- a").unwrap();
    repo.insert_release_notes("## 1.1.0\n\n- new".into()).unwrap();
    assert_eq!(fs::read_to_string(&file).unwrap(), "# Log\r\n\r\n## 1.1.0\r\n\r\n- new\r\n\r\n## 1.0.0\r\n\r\n- a");
    fs::write(&file, "# Log").unwrap();
    repo.insert_release_notes("## 1.1.0\n\n- new".into()).unwrap();
    assert_eq!(fs::read_to_string(&file).unwrap(), "# Log\n\n## 1.1.0\n\n- new\n");

    // A link can lead anywhere.
    let elsewhere = tmp.with_extension("elsewhere");
    fs::write(&elsewhere, "## 1.0.0\n").unwrap();
    fs::remove_file(&file).unwrap();
    std::os::unix::fs::symlink(&elsewhere, &file).unwrap();
    assert!(is(&repo.insert_release_notes("## 1.1.0".into()).unwrap_err(), "notes_no_changelog"));
    assert_eq!(fs::read_to_string(&elsewhere).unwrap(), "## 1.0.0\n");
    fs::remove_file(elsewhere).unwrap();
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn the_release_before_is_of_the_same_app() {
    let tmp = fresh_repo("notes-previous");
    for tag in ["web-v1.9.0", "admin-v5.0.0", "web-v1.10.0-rc.1", "web-v1.10.0", "web-v2.0.0-rc.1", "web-v2.0.0-rc.2", "web-v2.0.0", "nightly"] {
        commit_file(&tmp, "a.txt", tag, tag);
        git(&tmp, &["-c", "user.name=t", "tag", tag]);
    }
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let before = |to: &str| repo.previous_release(to.into()).unwrap().map(|t| t.replace("refs/tags/", "")).unwrap_or_default();
    assert_eq!(before("refs/tags/web-v2.0.0"), "web-v1.10.0");
    assert_eq!(before("refs/tags/web-v2.0.0-rc.2"), "web-v2.0.0-rc.1");
    assert_eq!(before("refs/tags/web-v1.10.0"), "web-v1.9.0");
    assert_eq!(before("refs/tags/admin-v5.0.0"), "");
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
#[ignore = "asks the real Claude"]
fn real_claude_drafts_notes() {
    let (tmp, repo) = released("notes-real");
    let notes = draft(&repo, AgentKind::Claude { setup: Default::default() }).unwrap();
    println!("{notes:#?}\n{}", notes.markdown);
    assert!(notes.markdown.starts_with("## 1.1.0\n\n### New\n"));
    fs::remove_dir_all(&tmp).unwrap();
}
