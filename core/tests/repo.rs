//! Builds fixture repos with the git CLI and checks RepoHandle against git's own answers.

use std::{fs, path::Path, process::Command};

use otto_core::{ChangeKind::*, ChangeRow, LogScope, RepoHandle};

fn git(dir: &Path, args: &[&str]) {
    let ok = Command::new("git")
        .args(["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"])
        .args(args)
        .current_dir(dir)
        .status()
        .unwrap()
        .success();
    assert!(ok, "git {args:?} failed");
}

fn git_out(dir: &Path, args: &[&str]) -> String {
    String::from_utf8(Command::new("git").args(args).current_dir(dir).output().unwrap().stdout).unwrap()
}

fn fresh_repo(name: &str) -> std::path::PathBuf {
    let tmp = std::env::temp_dir().join(format!("otto-{name}-{}", std::process::id()));
    let _ = fs::remove_dir_all(&tmp);
    fs::create_dir_all(&tmp).unwrap();
    git(&tmp, &["init", "-q", "-b", "main"]);
    // Otto commits here itself, and a machine may have no identity (CI).
    git(&tmp, &["config", "user.name", "t"]);
    git(&tmp, &["config", "user.email", "t@t"]);
    tmp
}

fn row(path: &str, kind: otto_core::ChangeKind, staged: bool) -> ChangeRow {
    ChangeRow { path: path.into(), kind, staged, added: None, removed: None }
}

#[test]
fn status_reports_staged_unstaged_and_untracked() {
    let tmp = fresh_repo("status");
    fs::write(tmp.join("a.txt"), "a\n").unwrap();
    fs::write(tmp.join("gone.txt"), "x\n").unwrap();
    git(&tmp, &["add", "."]);
    git(&tmp, &["commit", "-q", "-m", "init"]);

    fs::write(tmp.join("a.txt"), "a2\n").unwrap(); // unstaged modify
    fs::write(tmp.join("new.txt"), "n\n").unwrap();
    git(&tmp, &["add", "new.txt"]); // staged add
    fs::remove_file(tmp.join("gone.txt")).unwrap(); // unstaged delete
    fs::write(tmp.join("loose.txt"), "u\n").unwrap(); // untracked

    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    assert_eq!(repo.head_name().unwrap(), "main");
    let counted = |path: &str, kind, staged, added, removed| ChangeRow { added, removed, ..row(path, kind, staged) };
    assert_eq!(
        repo.status().unwrap(),
        vec![
            counted("new.txt", Added, true, Some(1), Some(0)),
            counted("a.txt", Modified, false, Some(1), Some(1)),
            counted("gone.txt", Deleted, false, Some(0), Some(1)),
            row("loose.txt", Untracked, false),
        ]
    );
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn log_covers_all_refs_with_graph_and_paging() {
    let tmp = fresh_repo("log");
    let commit = |msg: &str| {
        fs::write(tmp.join(format!("{msg}.txt")), msg).unwrap();
        git(&tmp, &["add", "."]);
        git(&tmp, &["commit", "-q", "-m", msg]);
    };
    commit("base");
    git(&tmp, &["switch", "-q", "-c", "feature"]);
    commit("feat");
    git(&tmp, &["switch", "-q", "main"]);
    commit("fix");
    git(&tmp, &["merge", "-q", "--no-ff", "-m", "merge feature", "feature"]);
    git(&tmp, &["tag", "v1"]);
    git(&tmp, &["switch", "-q", "-c", "side", "HEAD~1"]);
    commit("side work"); // second tip, not merged

    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let rows = repo.log(0, 100, LogScope::All).unwrap();

    let mut ours: Vec<_> = rows.iter().map(|r| r.id.clone()).collect();
    let mut theirs: Vec<_> = git_out(&tmp, &["rev-list", "--all"]).lines().map(String::from).collect();
    ours.sort();
    theirs.sort();
    assert_eq!(ours, theirs);

    let by_summary = |s: &str| rows.iter().find(|r| r.summary == s).unwrap();
    let merge = by_summary("merge feature");
    assert_eq!(merge.bottom.iter().filter(|e| e.from == merge.col).count(), 2, "merge has two parent edges");
    assert!(merge.refs.contains(&"main".to_string()) && merge.refs.contains(&"v1".to_string()));
    assert!(by_summary("side work").is_head);
    assert_eq!(by_summary("base").bottom, vec![], "root has no parent edges");

    // Every child appears before its parents.
    let pos = |id: &str| rows.iter().position(|r| r.id == id).unwrap();
    for r in &rows {
        for p in git_out(&tmp, &["rev-list", "--parents", "-n1", &r.id]).split_whitespace().skip(1) {
            assert!(pos(&r.id) < pos(p));
        }
    }

    let mut paged = repo.log(0, 2, LogScope::All).unwrap();
    paged.extend(repo.log(2, 100, LogScope::All).unwrap());
    assert_eq!(paged, rows);
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn diff_file_for_unstaged_staged_and_untracked() {
    use otto_core::LineKind::*;
    let tmp = fresh_repo("diff");
    fs::write(tmp.join("f.txt"), "one\ntwo\nthree\n").unwrap();
    git(&tmp, &["add", "."]);
    git(&tmp, &["commit", "-q", "-m", "init"]);
    fs::write(tmp.join("f.txt"), "one\n2\nthree\n").unwrap();
    git(&tmp, &["add", "f.txt"]);
    fs::write(tmp.join("f.txt"), "one\n2\nthree\nfour\n").unwrap();
    fs::write(tmp.join("new file.txt"), "hello\n").unwrap();

    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let kinds = |d: otto_core::FileDiff| -> Vec<_> {
        d.hunks.into_iter().flat_map(|h| h.lines).map(|l| (l.kind, l.text)).collect()
    };
    let s = |t: &str| t.to_string();

    let staged = repo.diff_file(row("f.txt", Modified, true)).unwrap();
    assert_eq!(kinds(staged), vec![(Context, s("one")), (Removed, s("two")), (Added, s("2")), (Context, s("three"))]);

    let unstaged = repo.diff_file(row("f.txt", Modified, false)).unwrap();
    assert_eq!(kinds(unstaged), vec![(Context, s("one")), (Context, s("2")), (Context, s("three")), (Added, s("four"))]);

    let untracked = repo.diff_file(row("new file.txt", Untracked, false)).unwrap();
    assert_eq!(kinds(untracked), vec![(Added, s("hello"))]);
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn watch_reports_worktree_and_refs_but_not_ignored_files() {
    use std::{
        sync::{Arc, Mutex, mpsc},
        time::Duration,
    };
    use otto_core::{ChangeEvent, RepoObserver};

    struct Tx(Mutex<mpsc::Sender<ChangeEvent>>);
    impl RepoObserver for Tx {
        fn on_change(&self, event: ChangeEvent) {
            let _ = self.0.lock().unwrap().send(event);
        }
    }

    let tmp = fresh_repo("watch");
    fs::write(tmp.join(".gitignore"), "target/\n").unwrap();
    git(&tmp, &["add", "."]);
    git(&tmp, &["commit", "-q", "-m", "init"]);
    fs::create_dir_all(tmp.join("target/debug")).unwrap();

    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let (tx, rx) = mpsc::channel();
    repo.watch(Arc::new(Tx(Mutex::new(tx)))).unwrap();
    // The commit above can be reported after the watch began, on a busy Mac well after. Events come in
    // order: once this file's is here and it is quiet, nothing from before is left.
    fs::write(tmp.join("settled.txt"), "").unwrap();
    while rx.recv_timeout(Duration::from_secs(10)).expect("the watcher reports a new file") != ChangeEvent::Worktree {}
    while rx.recv_timeout(Duration::from_millis(500)).is_ok() {}

    fs::write(tmp.join("target/debug/out.bin"), "build output").unwrap();
    assert!(rx.recv_timeout(Duration::from_millis(800)).is_err(), "ignored file must not trigger a refresh");

    fs::write(tmp.join("a.txt"), "hi").unwrap();
    assert_eq!(rx.recv_timeout(Duration::from_secs(3)), Ok(ChangeEvent::Worktree));

    git(&tmp, &["add", "a.txt"]);
    git(&tmp, &["commit", "-q", "-m", "add a"]);
    let got: Vec<_> = std::iter::from_fn(|| rx.recv_timeout(Duration::from_secs(2)).ok()).collect();
    assert!(got.contains(&ChangeEvent::Refs), "commit must report Refs, got {got:?}");
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn checkpoint_restore_and_undo() {
    let tmp = fresh_repo("checkpoint");
    let read = |p: &str| fs::read_to_string(tmp.join(p)).ok();
    fs::write(tmp.join("a.txt"), "v1").unwrap();
    git(&tmp, &["add", "."]);
    git(&tmp, &["commit", "-q", "-m", "init"]);

    fs::write(tmp.join("a.txt"), "v2").unwrap();
    fs::write(tmp.join("untracked.txt"), "keep me").unwrap();
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let before_status = git_out(&tmp, &["status", "--porcelain"]);
    let cp = repo.create_checkpoint("agent run 1".into()).unwrap();
    assert_eq!(git_out(&tmp, &["status", "--porcelain"]), before_status, "checkpoint touches nothing");
    assert_eq!(repo.checkpoints().unwrap()[0].label, "agent run 1");
    assert_eq!(repo.undo_label(), None, "creating a checkpoint is not an undoable operation");

    // An agent makes a mess.
    fs::write(tmp.join("a.txt"), "v3 broken").unwrap();
    fs::remove_file(tmp.join("untracked.txt")).unwrap();
    fs::write(tmp.join("junk.txt"), "junk").unwrap();

    repo.restore_checkpoint(cp.id, vec![]).unwrap();
    assert_eq!(read("a.txt").as_deref(), Some("v2"));
    assert_eq!(read("untracked.txt").as_deref(), Some("keep me"));
    assert_eq!(read("junk.txt").as_deref(), Some("junk"), "files newer than the checkpoint are left alone");

    assert_eq!(repo.undo_label().as_deref(), Some("Restore Checkpoint"));
    assert_eq!(repo.undo().unwrap(), "Restore Checkpoint");
    assert_eq!(read("a.txt").as_deref(), Some("v3 broken"));
    assert_eq!(read("untracked.txt"), None, "undo removes what the restore brought back");
    assert_eq!(repo.undo_label(), None);
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn stage_unstage_discard_files_with_undo() {
    let tmp = fresh_repo("stage");
    let read = |p: &str| fs::read_to_string(tmp.join(p)).ok();
    let porcelain = || git_out(&tmp, &["status", "--porcelain"]);
    fs::write(tmp.join("a.txt"), "a1").unwrap();
    fs::write(tmp.join("gone.txt"), "x").unwrap();
    git(&tmp, &["add", "."]);
    git(&tmp, &["commit", "-q", "-m", "init"]);

    fs::write(tmp.join("a.txt"), "a2").unwrap();
    fs::remove_file(tmp.join("gone.txt")).unwrap();
    fs::write(tmp.join("new [*].txt"), "n").unwrap(); // glob characters must be taken literally
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();

    repo.stage(vec!["a.txt".into(), "gone.txt".into(), "new [*].txt".into()]).unwrap();
    assert_eq!(porcelain(), "M  a.txt\nD  gone.txt\nA  \"new [*].txt\"\n");
    assert_eq!(repo.undo().unwrap(), "Stage");
    assert_eq!(porcelain(), " M a.txt\n D gone.txt\n?? \"new [*].txt\"\n");

    repo.stage(vec!["a.txt".into()]).unwrap();
    repo.unstage(vec!["a.txt".into()]).unwrap();
    assert_eq!(porcelain(), " M a.txt\n D gone.txt\n?? \"new [*].txt\"\n");

    let unstaged = |p: &str, kind| row(p, kind, false);
    repo.discard(vec![unstaged("a.txt", Modified), unstaged("gone.txt", Deleted), unstaged("new [*].txt", Untracked)]).unwrap();
    assert_eq!(porcelain(), "", "discard leaves a clean tree");
    assert_eq!(repo.undo_label().as_deref(), Some("Discard Changes"));
    repo.undo().unwrap();
    assert_eq!(read("a.txt").as_deref(), Some("a2"));
    assert_eq!(read("gone.txt"), None, "deletion comes back as a deletion");
    assert_eq!(read("new [*].txt").as_deref(), Some("n"), "discarded untracked file comes back");
    assert!(repo.discard(vec![row("a.txt", Modified, true)]).is_err(), "staged rows can't be discarded");
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn stage_unstage_discard_hunks_and_lines() {
    use otto_core::{HunkAction::*, LineKind};
    let tmp = fresh_repo("hunks");
    let lines: Vec<String> = (1..=20).map(|i| format!("line {i}")).collect();
    fs::write(tmp.join("f.txt"), lines.join("\n") + "\n").unwrap();
    git(&tmp, &["add", "."]);
    git(&tmp, &["commit", "-q", "-m", "init"]);

    let mut edited = lines.clone();
    edited[1] = "LINE 2".into();
    edited.insert(2, "extra".into());
    edited[18] = "LINE 18".into();
    fs::write(tmp.join("f.txt"), edited.join("\n") + "\n").unwrap();

    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let unstaged = row("f.txt", Modified, false);
    let staged = row("f.txt", Modified, true);
    let index = || git_out(&tmp, &["show", ":f.txt"]);
    let hunks = |r: &ChangeRow| repo.diff_file(r.clone()).unwrap().hunks;
    assert_eq!(hunks(&unstaged).len(), 2);

    // Whole second hunk.
    repo.apply_hunk(unstaged.clone(), hunks(&unstaged)[1].clone(), None, Stage).unwrap();
    assert!(index().contains("LINE 18") && !index().contains("LINE 2"));
    repo.apply_hunk(staged.clone(), hunks(&staged)[0].clone(), None, Unstage).unwrap();
    assert_eq!(git_out(&tmp, &["diff", "--cached"]), "");

    // Only the "+extra" line of the first hunk.
    let h = hunks(&unstaged)[0].clone();
    let extra = h.lines.iter().position(|l| l.kind == LineKind::Added && l.text == "extra").unwrap() as u32;
    repo.apply_hunk(unstaged.clone(), h, Some(vec![extra]), Stage).unwrap();
    assert!(index().starts_with("line 1\nline 2\nextra\nline 3\n"), "only the selected line is staged:\n{}", index());
    assert_eq!(repo.undo().unwrap(), "Stage Lines");
    assert_eq!(git_out(&tmp, &["diff", "--cached"]), "");

    // Discard the first hunk; undo brings it back.
    repo.apply_hunk(unstaged.clone(), hunks(&unstaged)[0].clone(), None, Discard).unwrap();
    let file = || fs::read_to_string(tmp.join("f.txt")).unwrap();
    assert!(!file().contains("LINE 2") && file().contains("LINE 18"));
    repo.undo().unwrap();
    assert_eq!(file(), edited.join("\n") + "\n");

    // A stale hunk (file changed since it was shown) is refused and changes nothing.
    let stale = hunks(&unstaged)[0].clone();
    fs::write(tmp.join("f.txt"), "rewritten\n").unwrap();
    assert!(repo.apply_hunk(unstaged.clone(), stale, None, Discard).is_err());
    assert_eq!(file(), "rewritten\n");
    assert!(repo.apply_hunk(staged, hunks(&unstaged)[0].clone(), None, Stage).is_err(), "wrong side");
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn commit_amend_hooks_and_undo() {
    let tmp = fresh_repo("commit");
    git(&tmp, &["config", "user.name", "t"]);
    git(&tmp, &["config", "user.email", "t@t"]);
    git(&tmp, &["config", "commit.gpgsign", "false"]);
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let head = || git_out(&tmp, &["rev-parse", "-q", "--verify", "HEAD"]).trim().to_string();
    let staged = || git_out(&tmp, &["diff", "--cached", "--name-only"]);

    // First commit, then undo back to an unborn branch with the file still staged.
    fs::write(tmp.join("a.txt"), "a").unwrap();
    repo.stage(vec!["a.txt".into()]).unwrap();
    assert!(repo.commit("  ".into(), false).is_err(), "empty message is refused");
    repo.commit("First\n\nBody line".into(), false).unwrap();
    assert_eq!(repo.head_message().unwrap(), "First\n\nBody line");
    assert_eq!(repo.undo().unwrap(), "Commit");
    assert_eq!(head(), "");
    assert_eq!(staged(), "a.txt\n");
    repo.commit("First".into(), false).unwrap();
    let first = head();

    // Amend keeps the message when none is given; undo restores the original commit.
    fs::write(tmp.join("b.txt"), "b").unwrap();
    repo.stage(vec!["b.txt".into()]).unwrap();
    repo.commit(String::new(), true).unwrap();
    assert_ne!(head(), first);
    assert_eq!(repo.head_message().unwrap(), "First");
    assert_eq!(git_out(&tmp, &["show", "--name-only", "--format=", "HEAD"]), "a.txt\nb.txt\n");
    assert_eq!(repo.undo().unwrap(), "Amend Commit");
    assert_eq!(head(), first);
    assert_eq!(staged(), "b.txt\n");

    // A failing pre-commit hook blocks the commit and its output reaches the user.
    let hook = tmp.join(".git/hooks/pre-commit");
    fs::write(&hook, "#!/bin/sh\necho 'lint failed: fix main.rs' >&2\nexit 1\n").unwrap();
    #[cfg(unix)]
    fs::set_permissions(&hook, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
    let err = repo.commit("Second".into(), false).unwrap_err().to_string();
    assert!(err.contains("lint failed"), "{err}");
    assert_eq!(head(), first);
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn branches_list_checkout_create_delete_with_undo() {
    // A bare "origin" with main + feat, cloned locally.
    let base = fresh_repo("branches-origin");
    fs::write(base.join("a.txt"), "a").unwrap();
    git(&base, &["add", "."]);
    git(&base, &["commit", "-q", "-m", "init"]);
    git(&base, &["branch", "feat"]);
    let origin = base.with_extension("git");
    let tmp = base.with_extension("clone");
    let _ = fs::remove_dir_all(&origin);
    let _ = fs::remove_dir_all(&tmp);
    let parent = base.parent().unwrap();
    git(parent, &["clone", "-q", "--bare", base.to_str().unwrap(), origin.to_str().unwrap()]);
    git(parent, &["clone", "-q", origin.to_str().unwrap(), tmp.to_str().unwrap()]);

    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let names = || repo.branches().unwrap().into_iter().map(|b| (b.name, b.remote, b.is_head)).collect::<Vec<_>>();
    let s = |n: &str| n.to_string();
    assert_eq!(names(), vec![(s("main"), false, true), (s("origin/feat"), true, false), (s("origin/main"), true, false)]);

    // Local commit: main is 1 ahead of origin/main.
    fs::write(tmp.join("b.txt"), "b").unwrap();
    git(&tmp, &["add", "."]);
    git(&tmp, &["commit", "-q", "-m", "local"]);
    let main = repo.branches().unwrap().into_iter().find(|b| b.name == "main").unwrap();
    assert_eq!((main.upstream.as_deref(), main.ahead, main.behind), (Some("origin/main"), 1, 0));

    // Checkout a remote branch: creates a tracking local branch; undo removes it again.
    repo.checkout("origin/feat".into(), true).unwrap();
    assert_eq!(repo.head_name().unwrap(), "feat");
    repo.undo().unwrap();
    assert_eq!(repo.head_name().unwrap(), "main");
    assert!(!names().contains(&(s("feat"), false, false)));

    // Create + switch, undo goes back and deletes it.
    repo.create_branch("topic".into(), None, true).unwrap();
    assert_eq!(repo.head_name().unwrap(), "topic");
    repo.undo().unwrap();
    assert_eq!(repo.head_name().unwrap(), "main");
    assert!(names().iter().all(|(n, _, _)| n != "topic"));

    // Unmerged branch: plain delete is refused, force works, undo restores it at the same commit.
    repo.create_branch("wip".into(), None, true).unwrap();
    fs::write(tmp.join("c.txt"), "c").unwrap();
    git(&tmp, &["add", "."]);
    git(&tmp, &["commit", "-q", "-m", "wip"]);
    let wip = git_out(&tmp, &["rev-parse", "wip"]);
    repo.checkout("main".into(), false).unwrap();
    assert!(repo.delete_branch("wip".into(), false).unwrap_err().to_string().contains("not fully merged"));
    repo.delete_branch("wip".into(), true).unwrap();
    assert_eq!(repo.undo().unwrap(), "Delete Branch wip");
    assert_eq!(git_out(&tmp, &["rev-parse", "wip"]), wip);
    for d in [&base, &origin, &tmp] {
        fs::remove_dir_all(d).unwrap();
    }
}

#[test]
fn fetch_pull_push_between_two_clones() {
    let base = fresh_repo("sync-origin");
    fs::write(base.join("a.txt"), "a").unwrap();
    git(&base, &["add", "."]);
    git(&base, &["commit", "-q", "-m", "init"]);
    let parent = base.parent().unwrap().to_path_buf();
    let origin = base.with_extension("git");
    let (a, b) = (base.with_extension("a"), base.with_extension("b"));
    for d in [&origin, &a, &b] {
        let _ = fs::remove_dir_all(d);
    }
    git(&parent, &["clone", "-q", "--bare", base.to_str().unwrap(), origin.to_str().unwrap()]);
    for d in [&a, &b] {
        git(&parent, &["clone", "-q", origin.to_str().unwrap(), d.to_str().unwrap()]);
        for kv in [["user.name", "t"], ["user.email", "t@t"], ["commit.gpgsign", "false"], ["pull.ff", "only"]] {
            git(d, &["config", kv[0], kv[1]]);
        }
    }
    let ra = RepoHandle::open(a.display().to_string()).unwrap();
    let rb = RepoHandle::open(b.display().to_string()).unwrap();
    let head = |d: &std::path::Path| git_out(d, &["rev-parse", "HEAD"]);

    // B commits and pushes; push isn't undoable and blocks undoing the pushed commit.
    fs::write(b.join("b.txt"), "b").unwrap();
    rb.stage(vec!["b.txt".into()]).unwrap();
    rb.commit("from b".into(), false).unwrap();
    rb.push(false).unwrap();
    assert_eq!(rb.undo_label(), None);
    assert!(rb.undo().is_err());

    // A first push of a new branch sets its upstream.
    rb.create_branch("topic".into(), None, true).unwrap();
    rb.push(false).unwrap();
    let topic = rb.branches().unwrap().into_iter().find(|x| x.name == "topic").unwrap();
    assert_eq!(topic.upstream.as_deref(), Some("origin/topic"));

    // A fetches (sees it's behind), pulls, and can undo the pull.
    ra.fetch().unwrap();
    let main = ra.branches().unwrap().into_iter().find(|x| x.name == "main").unwrap();
    assert_eq!(main.behind, 1);
    assert!(ra.branches().unwrap().iter().any(|x| x.name == "origin/topic"));
    let before = head(&a);
    ra.pull().unwrap();
    assert_eq!(head(&a), git_out(&origin, &["rev-parse", "main"]), "fast-forwarded to origin/main");
    assert_eq!(ra.undo().unwrap(), "Pull");
    assert_eq!(head(&a), before);

    // Up-to-date pull leaves no undo entry.
    ra.pull().unwrap();
    ra.pull().unwrap();
    assert_eq!(ra.undo_label().as_deref(), Some("Pull"));
    for d in [&base, &origin, &a, &b] {
        fs::remove_dir_all(d).unwrap();
    }
}

/// A fake agent: a shell script that checks what it was sent and answers with fixed JSON.
#[cfg(unix)]
fn fake_agent(name: &str, body: &str) -> otto_core::AgentKind {
    use std::os::unix::fs::PermissionsExt;
    let path = std::env::temp_dir().join(format!("otto-agent-{name}-{}.sh", std::process::id()));
    fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).unwrap();
    otto_core::AgentKind::Custom { command: path.display().to_string() }
}

#[cfg(unix)]
#[test]
fn suggest_commit_message_with_fake_agent() {
    let tmp = fresh_repo("suggest");
    fs::write(tmp.join("a.txt"), "a").unwrap();
    git(&tmp, &["add", "."]);
    git(&tmp, &["commit", "-q", "-m", "feat(core): initial import"]);
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();

    // Only answers if the prompt carries the staged diff and the repo's style.
    let agent = fake_agent(
        "commitmsg",
        r#"p=$(cat)
case "$p" in *"feat(core): initial import"*"+hello"*) ;; *) echo "bad prompt" >&2; exit 1;; esac
cat <<'JSON'
{"subject":"feat(core): greet the user\nsecond line dropped","body":"Adds a greeting."}
JSON"#,
    );
    assert!(repo.suggest_commit_message(agent.clone(), Default::default()).unwrap_err().to_string().contains("Stage some changes"));

    fs::write(tmp.join("a.txt"), "hello\n").unwrap();
    repo.stage(vec!["a.txt".into()]).unwrap();
    assert_eq!(repo.suggest_commit_message(agent.clone(), Default::default()).unwrap(), "feat(core): greet the user\n\nAdds a greeting.");
    assert_eq!(repo.undo_label().as_deref(), Some("Stage"), "suggesting changes nothing");

    // Secrets never reach the agent.
    fs::write(tmp.join(".env"), "TOKEN=1").unwrap();
    repo.stage(vec![".env".into()]).unwrap();
    assert!(repo.suggest_commit_message(agent, Default::default()).unwrap_err().to_string().contains(".env is excluded"));
    fs::remove_dir_all(&tmp).unwrap();
}

/// Real Claude through the user's login. Run by hand:
/// `cargo test -p otto-core --test repo real_claude -- --ignored --nocapture`
#[test]
#[ignore]
fn real_claude_commit_message() {
    let tmp = fresh_repo("real-suggest");
    fs::write(tmp.join("calc.py"), "def add(a, b):\n    return a + b\n").unwrap();
    git(&tmp, &["add", "."]);
    git(&tmp, &["commit", "-q", "-m", "feat: add calculator"]);
    fs::write(tmp.join("calc.py"), "def add(a, b):\n    return a + b\n\n\ndef div(a, b):\n    if b == 0:\n        raise ZeroDivisionError(\"b must not be 0\")\n    return a / b\n").unwrap();
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    repo.stage(vec!["calc.py".into()]).unwrap();
    let msg = repo.suggest_commit_message(otto_core::AgentKind::Claude { setup: Default::default() }, Default::default()).unwrap();
    println!("---\n{msg}\n---");
    assert!(msg.lines().next().unwrap().len() <= 72);
    fs::remove_dir_all(&tmp).unwrap();
}

/// main and feature both change line 2 of f.txt and g.txt.
fn conflicting_repo(name: &str) -> std::path::PathBuf {
    let tmp = fresh_repo(name);
    for kv in [["user.name", "t"], ["user.email", "t@t"], ["commit.gpgsign", "false"], ["merge.conflictStyle", "merge"]] {
        git(&tmp, &["config", kv[0], kv[1]]);
    }
    fs::write(tmp.join("f.txt"), "line1\nshared\nline3\n").unwrap();
    fs::write(tmp.join("g.txt"), "g1\nshared\n").unwrap();
    git(&tmp, &["add", "."]);
    git(&tmp, &["commit", "-q", "-m", "base"]);
    git(&tmp, &["switch", "-q", "-c", "feature"]);
    fs::write(tmp.join("f.txt"), "line1\nfeature\nline3\n").unwrap();
    fs::write(tmp.join("g.txt"), "g1\nfeature g\n").unwrap();
    git(&tmp, &["commit", "-qam", "feature change"]);
    git(&tmp, &["switch", "-q", "main"]);
    fs::write(tmp.join("f.txt"), "line1\nmain\nline3\n").unwrap();
    fs::write(tmp.join("g.txt"), "g1\nmain g\n").unwrap();
    git(&tmp, &["commit", "-qam", "main change"]);
    tmp
}

#[test]
fn merge_conflicts_resolve_continue_and_undo() {
    use otto_core::{OperationKind, Side};
    let tmp = conflicting_repo("conflicts");
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let read = |p: &str| fs::read_to_string(tmp.join(p)).unwrap();
    let main_tip = git_out(&tmp, &["rev-parse", "HEAD"]);

    repo.merge("feature".into()).unwrap();
    let state = repo.operation_state().unwrap().unwrap();
    assert_eq!(state.kind, OperationKind::Merge);
    assert_eq!(state.conflicted, vec!["f.txt".to_string(), "g.txt".to_string()]);
    assert!(repo.status().unwrap().iter().any(|r| r.path == "f.txt" && r.kind == Conflicted));

    let regions = repo.conflict_regions("f.txt".into()).unwrap();
    assert_eq!((regions[0].ours.as_str(), regions[0].theirs.as_str()), ("main\n", "feature\n"));
    assert_eq!(regions[0].theirs_label, "feature");
    assert!(repo.mark_resolved("f.txt".into()).is_err(), "markers still there");
    assert!(repo.continue_operation().is_err(), "conflicts left");

    // Region resolution: only the region changes; undo brings the conflict back.
    repo.resolve_regions("f.txt".into(), vec!["main and feature\n".into()]).unwrap();
    assert_eq!(read("f.txt"), "line1\nmain and feature\nline3\n");
    assert_eq!(repo.operation_state().unwrap().unwrap().conflicted, vec!["g.txt".to_string()]);
    repo.undo().unwrap();
    assert!(read("f.txt").contains("<<<<<<<"));
    assert_eq!(repo.operation_state().unwrap().unwrap().conflicted.len(), 2);
    repo.resolve_regions("f.txt".into(), vec!["main and feature\n".into()]).unwrap();

    // Whole-file side.
    repo.resolve_side("g.txt".into(), Side::Theirs).unwrap();
    assert_eq!(read("g.txt"), "g1\nfeature g\n");

    repo.continue_operation().unwrap();
    assert_eq!(repo.operation_state().unwrap(), None);
    assert_eq!(git_out(&tmp, &["rev-list", "--parents", "-n1", "HEAD"]).split_whitespace().count(), 3, "merge commit");

    // Undo the merge commit; the older "Resolve" entries can't apply any more and are dropped.
    assert_eq!(repo.undo().unwrap(), "Continue merge");
    assert_eq!(git_out(&tmp, &["rev-parse", "HEAD"]), main_tip);
    let e = repo.undo().unwrap_err().to_string();
    assert!(e.contains("removed from the undo history"), "{e}");
    assert!(!read("g.txt").contains("<<<<<<<"), "a stale resolve undo must not write markers");
    assert_eq!(git_out(&tmp, &["status", "--porcelain"]), "", "tree is clean after undoing the merge");

    // Rebase stopping on a conflict, then abort.
    repo.rebase("feature".into()).unwrap();
    assert_eq!(repo.operation_state().unwrap().unwrap().kind, OperationKind::Rebase);
    repo.abort_operation().unwrap();
    assert_eq!(repo.operation_state().unwrap(), None);
    assert_eq!(git_out(&tmp, &["rev-parse", "HEAD"]), main_tip);
    fs::remove_dir_all(&tmp).unwrap();
}

#[cfg(unix)]
#[test]
fn ai_proposals_for_conflicts_with_fake_agent() {
    use otto_core::Confidence;
    let tmp = conflicting_repo("ai-conflicts");
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    repo.merge("feature".into()).unwrap();

    // Answers only if both sides' commit subjects and contents reached it.
    let agent = fake_agent(
        "resolve",
        r#"p=$(cat)
case "$p" in *"main change"*"feature change"*"--- ours (HEAD) ---"*) ;; *) echo "bad prompt" >&2; exit 1;; esac
case "$p" in
  *"g1"*) echo '{"resolutions":[]}' ;;
  *) echo '{"resolutions":[{"id":0,"resolution":"main and feature","explanation":"Kept both.","confidence":"high"}]}' ;;
esac"#,
    );
    let f = repo.propose_resolutions("f.txt".into(), agent.clone()).unwrap();
    assert_eq!(f.len(), 1);
    assert_eq!(f[0].resolution.as_deref(), Some("main and feature\n"), "trailing newline fitted to the region");
    assert_eq!((f[0].confidence, f[0].explanation.as_str()), (Confidence::High, "Kept both."));
    assert_eq!(repo.undo_label().as_deref(), Some("Merge feature"), "proposing changes nothing");

    let g = repo.propose_resolutions("g.txt".into(), agent.clone()).unwrap();
    assert_eq!(g[0].resolution, None);
    assert!(g[0].error.as_deref().unwrap().contains("skipped"));

    // The user accepts f's proposal: only the region changes.
    repo.resolve_regions("f.txt".into(), vec![f[0].resolution.clone().unwrap()]).unwrap();
    assert_eq!(fs::read_to_string(tmp.join("f.txt")).unwrap(), "line1\nmain and feature\nline3\n");

    assert!(repo.propose_resolutions(".env".into(), agent).unwrap_err().to_string().contains("excluded"));
    fs::remove_dir_all(&tmp).unwrap();
}

/// Real Claude through the user's login. Run by hand:
/// `cargo test -p otto-core --test repo real_claude -- --ignored --nocapture`
#[test]
#[ignore]
fn real_claude_resolves_a_conflict() {
    let tmp = fresh_repo("real-conflict");
    for kv in [["user.name", "t"], ["user.email", "t@t"], ["commit.gpgsign", "false"]] {
        git(&tmp, &["config", kv[0], kv[1]]);
    }
    fs::write(tmp.join("app.py"), "def greet(name):\n    return \"Hello \" + name\n\nVERSION = 1\n").unwrap();
    git(&tmp, &["add", "."]);
    git(&tmp, &["commit", "-q", "-m", "base"]);
    git(&tmp, &["switch", "-q", "-c", "feature"]);
    fs::write(tmp.join("app.py"), "def greet(name):\n    return f\"Hello, {name}!\"\n\nVERSION = 2\n").unwrap();
    git(&tmp, &["commit", "-qam", "Use an f-string and punctuation in greet"]);
    git(&tmp, &["switch", "-q", "main"]);
    fs::write(tmp.join("app.py"), "def greet(name: str) -> str:\n    return \"Hello \" + name.title()\n\nVERSION = 3\n").unwrap();
    git(&tmp, &["commit", "-qam", "Add type hints and title-case names"]);
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    repo.merge("feature".into()).unwrap();

    let proposals = repo.propose_resolutions("app.py".into(), otto_core::AgentKind::Claude { setup: Default::default() }).unwrap();
    for (i, p) in proposals.iter().enumerate() {
        println!("--- region {i} ({:?}) {}\n{}", p.confidence, p.explanation, p.resolution.as_deref().unwrap_or("<none>"));
    }
    let resolutions: Vec<String> = proposals.into_iter().map(|p| p.resolution.expect("every region resolved")).collect();
    repo.resolve_regions("app.py".into(), resolutions).unwrap();
    let out = fs::read_to_string(tmp.join("app.py")).unwrap();
    println!("=== app.py\n{out}");
    assert!(!out.contains("<<<<<<<"));
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn worktrees_add_open_remove_with_undo() {
    let tmp = fresh_repo("worktrees");
    fs::write(tmp.join("a.txt"), "a").unwrap();
    git(&tmp, &["add", "."]);
    git(&tmp, &["commit", "-q", "-m", "init"]);
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();

    let path = repo.default_worktree_path("agent/task-1".into()).unwrap();
    assert!(path.ends_with(&format!("{}.worktrees/agent-task-1", tmp.file_name().unwrap().to_string_lossy())), "{path}");
    let _ = fs::remove_dir_all(std::path::Path::new(&path).parent().unwrap());

    repo.add_worktree(path.clone(), "agent/task-1".into(), true, None).unwrap();
    let rows = repo.worktrees().unwrap();
    assert_eq!(rows.len(), 2);
    assert!(rows[0].is_main && rows[0].is_current);
    assert_eq!(rows[1].branch.as_deref(), Some("agent/task-1"));

    // A handle on the linked worktree sees it as current and has its own status.
    let linked = RepoHandle::open(path.clone()).unwrap();
    assert_eq!(linked.head_name().unwrap(), "agent/task-1");
    fs::write(std::path::Path::new(&path).join("agent.txt"), "work").unwrap();
    assert_eq!(linked.status().unwrap().len(), 1);
    assert!(repo.status().unwrap().is_empty(), "the main worktree is untouched");
    assert!(linked.worktrees().unwrap()[1].is_current);
    assert!(linked.remove_worktree(path.clone(), false).is_err(), "can't remove the worktree you're in");

    // Dirty: plain remove refuses, force works, undo puts the branch back there.
    assert!(repo.remove_worktree(path.clone(), false).is_err());
    repo.remove_worktree(path.clone(), true).unwrap();
    assert!(!std::path::Path::new(&path).exists());
    assert_eq!(repo.undo().unwrap(), "Remove Worktree agent/task-1");
    assert_eq!(RepoHandle::open(path.clone()).unwrap().head_name().unwrap(), "agent/task-1");

    // Undo of add removes the worktree and its new branch.
    repo.remove_worktree(path.clone(), false).unwrap();
    repo.undo().unwrap();
    repo.remove_worktree(path.clone(), false).unwrap();
    fs::remove_dir_all(&tmp).unwrap();
    let _ = fs::remove_dir_all(std::path::Path::new(&path).parent().unwrap());
}

#[test]
fn ai_setting_and_commit_graph_maintenance() {
    let tmp = fresh_repo("settings");
    fs::write(tmp.join("a.txt"), "a").unwrap();
    git(&tmp, &["add", "."]);
    git(&tmp, &["commit", "-q", "-m", "init"]);
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();

    assert!(repo.ai_enabled().unwrap());
    repo.set_ai_enabled(false).unwrap();
    assert!(!repo.ai_enabled().unwrap());
    assert_eq!(git_out(&tmp, &["config", "--local", "otto.ai"]).trim(), "false");
    repo.set_ai_enabled(true).unwrap();
    assert!(repo.ai_enabled().unwrap());

    assert_eq!(repo.editor().unwrap(), "");
    repo.set_editor(String::new()).unwrap(); // clearing an unset editor is fine
    repo.set_editor("/Applications/My Editor.app".into()).unwrap();
    assert_eq!(repo.editor().unwrap(), "/Applications/My Editor.app");
    repo.set_editor(String::new()).unwrap();
    assert_eq!(repo.editor().unwrap(), "");

    assert!(repo.maintain().unwrap(), "first run writes the commit-graph");
    assert!(tmp.join(".git/objects/info/commit-graph").exists() || tmp.join(".git/objects/info/commit-graphs").exists());
    assert!(!repo.maintain().unwrap(), "fresh graph: nothing to do");
    assert_eq!(repo.log(0, 10, LogScope::All).unwrap().len(), 1, "history still reads with the graph in place");
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn commit_detail_files_and_diffs() {
    use otto_core::FileChange;
    let tmp = fresh_repo("history");
    fs::write(tmp.join("a.txt"), "one\ntwo\n").unwrap();
    fs::write(tmp.join("old name.txt"), "keep\nkeep\nkeep\nkeep\n").unwrap();
    fs::write(tmp.join("gone.txt"), "x\n").unwrap();
    git(&tmp, &["add", "."]);
    git(&tmp, &["commit", "-q", "-m", "root"]);
    let root = git_out(&tmp, &["rev-parse", "HEAD"]).trim().to_string();

    fs::write(tmp.join("a.txt"), "one\n2\nthree\n").unwrap();
    git(&tmp, &["mv", "old name.txt", "new name.txt"]);
    git(&tmp, &["rm", "-q", "gone.txt"]);
    fs::write(tmp.join("pic.bin"), [0u8, 1, 2, 0, 255]).unwrap();
    git(&tmp, &["add", "."]);
    git(&tmp, &["commit", "-q", "-m", "change things", "-m", "with a body"]);
    let second = git_out(&tmp, &["rev-parse", "HEAD"]).trim().to_string();

    // A merge commit: its files are what it brought in, compared to the first parent.
    git(&tmp, &["switch", "-q", "-c", "side", &root]);
    fs::write(tmp.join("side.txt"), "s\n").unwrap();
    git(&tmp, &["add", "."]);
    git(&tmp, &["commit", "-q", "-m", "side"]);
    git(&tmp, &["switch", "-q", "main"]);
    git(&tmp, &["merge", "-q", "--no-ff", "-m", "merge side", "side"]);
    let merge = git_out(&tmp, &["rev-parse", "HEAD"]).trim().to_string();

    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let d = repo.commit_detail(second.clone()).unwrap();
    assert_eq!((d.message.as_str(), d.author.as_str(), d.email.as_str()), ("change things\n\nwith a body", "t", "t@t"));
    assert_eq!(d.parents, vec![root.clone()]);
    assert_eq!(repo.commit_detail(merge.clone()).unwrap().refs, vec!["main".to_string()]);
    assert!(repo.commit_detail("zz".into()).is_err());

    let files = repo.commit_files(second.clone()).unwrap();
    let f = |path: &str| files.iter().find(|f| f.path == path).unwrap_or_else(|| panic!("{path} in {files:?}")).clone();
    assert_eq!((f("a.txt").kind, f("a.txt").added, f("a.txt").removed), (Modified, Some(2), Some(1)));
    assert_eq!((f("new name.txt").kind, f("new name.txt").old_path.as_deref()), (Renamed, Some("old name.txt")));
    assert_eq!(f("gone.txt").kind, Deleted);
    assert_eq!((f("pic.bin").kind, f("pic.bin").added), (otto_core::ChangeKind::Added, None));
    assert_eq!(files.len(), 4);

    let diff = repo.commit_file_diff(second.clone(), f("a.txt")).unwrap();
    let texts: Vec<_> = diff.hunks[0].lines.iter().map(|l| (l.kind, l.text.as_str())).collect();
    use otto_core::LineKind::*;
    assert_eq!(texts, vec![(Context, "one"), (Removed, "two"), (Added, "2"), (Added, "three")]);
    assert!(repo.commit_file_diff(second.clone(), f("pic.bin")).unwrap().binary);
    assert!(repo.commit_file_diff(second, f("new name.txt")).unwrap().hunks.is_empty(), "pure rename");

    let root_files: Vec<String> = repo.commit_files(root.clone()).unwrap().into_iter().map(|f: FileChange| f.path).collect();
    assert_eq!(root_files, vec!["a.txt", "gone.txt", "old name.txt"]);
    let root_diff = repo.commit_file_diff(root, FileChange { path: "a.txt".into(), old_path: None, kind: otto_core::ChangeKind::Added, added: None, removed: None }).unwrap();
    assert_eq!(root_diff.hunks[0].lines.len(), 2);

    let merged: Vec<String> = repo.commit_files(merge).unwrap().into_iter().map(|f| f.path).collect();
    assert_eq!(merged, vec!["side.txt"]);
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn log_scopes_remote_groups_and_tags() {
    let up = fresh_repo("scope-up");
    let commit = |dir: &Path, msg: &str| {
        fs::write(dir.join(format!("{msg}.txt")), msg).unwrap();
        git(dir, &["add", "."]);
        git(dir, &["commit", "-q", "-m", msg]);
    };
    commit(&up, "base");
    let down = std::env::temp_dir().join(format!("otto-scope-down-{}", std::process::id()));
    let _ = fs::remove_dir_all(&down);
    git(&up, &["clone", "-q", &up.display().to_string(), &down.display().to_string()]);
    git(&up, &["switch", "-q", "-c", "remote-only"]);
    commit(&up, "upstream work");
    git(&down, &["fetch", "-q"]);
    git(&down, &["switch", "-q", "-c", "side"]);
    commit(&down, "local side");
    git(&down, &["switch", "-q", "main"]);
    git(&down, &["tag", "-a", "v1", "-m", "one"]);

    let repo = RepoHandle::open(down.display().to_string()).unwrap();
    let summaries = |scope| repo.log(0, 100, scope).unwrap().into_iter().map(|r| r.summary).collect::<Vec<_>>();
    assert_eq!(summaries(LogScope::Current), vec!["base"]);
    let local = summaries(LogScope::Local);
    assert!(local.contains(&"local side".into()) && !local.contains(&"upstream work".into()), "{local:?}");
    assert!(summaries(LogScope::All).contains(&"upstream work".into()));

    let remote = repo.branches().unwrap().into_iter().find(|b| b.name == "origin/remote-only").unwrap();
    assert_eq!(remote.remote_name.as_deref(), Some("origin"));
    let tags = repo.tags().unwrap();
    assert_eq!(tags.len(), 1);
    assert_eq!(tags[0].id, git_out(&down, &["rev-parse", "HEAD"]).trim(), "annotated tag is peeled to its commit");
    fs::remove_dir_all(&up).unwrap();
    fs::remove_dir_all(&down).unwrap();
}

#[test]
fn search_commits_by_hash_author_message_and_branch() {
    let tmp = fresh_repo("search");
    let commit = |msg: &str, author: &str| {
        fs::write(tmp.join("f.txt"), msg).unwrap();
        git(&tmp, &["add", "."]);
        let who = format!("{author} <{}@example.com>", author.to_lowercase());
        git(&tmp, &["commit", "-q", "--author", &who, "-m", msg]);
    };
    commit("Add parser", "Ada");
    commit("Fix crash\n\nThe Parser panicked on empty input", "Linus");
    git(&tmp, &["switch", "-q", "-c", "feature/login"]);
    commit("Login screen", "Grace");
    git(&tmp, &["switch", "-q", "main"]);

    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let find = |q: &str| repo.search_commits(q.into(), LogScope::All, 100).unwrap().into_iter().map(|r| r.summary).collect::<Vec<_>>();
    assert_eq!(find("parser"), vec!["Fix crash", "Add parser"], "body text counts, case-insensitive");
    assert_eq!(find("msg:empty input"), vec!["Fix crash"]);
    assert_eq!(find("author:ada"), vec!["Add parser"]);
    assert_eq!(find("grace@example"), vec!["Login screen"]);
    assert_eq!(find("branch:login"), vec!["Login screen"]);
    let head = git_out(&tmp, &["rev-parse", "HEAD"]);
    assert_eq!(find(&head[..7]), vec!["Fix crash"]);
    assert_eq!(find(&format!("sha:{}", head[..7].to_uppercase())), vec!["Fix crash"]);
    assert!(find("nothing like this").is_empty());
    assert_eq!(repo.search_commits("parser".into(), LogScope::All, 1).unwrap().len(), 1, "limit");
    assert!(repo.search_commits("login".into(), LogScope::Current, 100).unwrap().is_empty(), "scope");
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn reset_cherry_pick_file_changes_identity_and_remotes_with_undo() {
    use otto_core::ResetMode;
    let tmp = fresh_repo("rewrite");
    let commit = |file: &str, text: &str, msg: &str| {
        fs::write(tmp.join(file), text).unwrap();
        git(&tmp, &["add", "."]);
        git(&tmp, &["commit", "-q", "-m", msg]);
        git_out(&tmp, &["rev-parse", "HEAD"]).trim().to_string()
    };
    let base = commit("a.txt", "1\n", "base");
    commit("a.txt", "1\n2\n", "two");
    let tip = commit("b.txt", "b\n", "add b");
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let staged = || git_out(&tmp, &["diff", "--cached", "--name-only"]);

    // Soft keeps the changes staged; undo puts the branch back.
    repo.reset(base.clone(), ResetMode::Soft).unwrap();
    assert_eq!(git_out(&tmp, &["rev-parse", "HEAD"]).trim(), base);
    assert_eq!(staged(), "a.txt\nb.txt\n");
    repo.undo().unwrap();
    assert_eq!(git_out(&tmp, &["rev-parse", "HEAD"]).trim(), tip);
    assert_eq!(staged(), "");

    // Mixed: unstaged; hard: gone, together with an uncommitted edit, and undo brings both back.
    repo.reset(base.clone(), ResetMode::Mixed).unwrap();
    assert_eq!(staged(), "");
    assert_eq!(fs::read_to_string(tmp.join("a.txt")).unwrap(), "1\n2\n");
    repo.undo().unwrap();
    fs::write(tmp.join("a.txt"), "1\n2\nwip\n").unwrap();
    repo.reset(base.clone(), ResetMode::Hard).unwrap();
    assert_eq!(fs::read_to_string(tmp.join("a.txt")).unwrap(), "1\n");
    assert!(!tmp.join("b.txt").exists());
    repo.undo().unwrap();
    assert_eq!(git_out(&tmp, &["rev-parse", "HEAD"]).trim(), tip);
    assert_eq!(fs::read_to_string(tmp.join("a.txt")).unwrap(), "1\n2\nwip\n");
    assert_eq!(fs::read_to_string(tmp.join("b.txt")).unwrap(), "b\n");
    git(&tmp, &["checkout", "-q", "--", "a.txt"]);

    // Cherry-pick two commits from another branch, handed over newest first: applied oldest first.
    git(&tmp, &["switch", "-q", "-c", "side", &base]);
    let c1 = commit("c.txt", "c\n", "c one");
    let c2 = commit("c.txt", "c\nc2\n", "c two");
    git(&tmp, &["switch", "-q", "main"]);
    repo.cherry_pick(vec![c2, c1.clone()]).unwrap();
    assert_eq!(git_out(&tmp, &["log", "--format=%s", "-2"]), "c two\nc one\n");
    repo.undo().unwrap();
    assert_eq!(git_out(&tmp, &["rev-parse", "HEAD"]).trim(), tip);

    // One file's change from a commit: applied to the working tree and index, then undone.
    repo.apply_file_change(c1.clone(), "c.txt".into(), None).unwrap();
    assert_eq!(fs::read_to_string(tmp.join("c.txt")).unwrap(), "c\n");
    assert_eq!(staged(), "c.txt\n");
    repo.undo().unwrap();
    assert!(!tmp.join("c.txt").exists());
    assert_eq!(staged(), "");

    // A file as it was in an older commit.
    repo.restore_file(base.clone(), "a.txt".into()).unwrap();
    assert_eq!(fs::read_to_string(tmp.join("a.txt")).unwrap(), "1\n");
    repo.undo().unwrap();
    assert_eq!(fs::read_to_string(tmp.join("a.txt")).unwrap(), "1\n2\n");
    assert_eq!(git_out(&tmp, &["status", "--porcelain"]), "");

    // Identity per repository, remotes with undo.
    repo.set_identity("Ada".into(), "ada@example.com".into(), true).unwrap();
    let id = repo.identity().unwrap();
    assert_eq!((id.name.as_str(), id.email.as_str(), id.local), ("Ada", "ada@example.com", true));
    repo.set_remote("origin".into(), "https://example.com/a.git".into()).unwrap();
    repo.set_remote("origin".into(), "https://example.com/b.git".into()).unwrap();
    assert_eq!(repo.remotes().unwrap()[0].url, "https://example.com/b.git");
    repo.undo().unwrap();
    assert_eq!(repo.remotes().unwrap()[0].url, "https://example.com/a.git");
    repo.remove_remote("origin".into()).unwrap();
    assert!(repo.remotes().unwrap().is_empty());
    repo.undo().unwrap();
    assert_eq!(repo.remotes().unwrap().len(), 1);
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn history_leaves_out_checkpoints() {
    let tmp = fresh_repo("hidden-refs");
    fs::write(tmp.join("a.txt"), "a\n").unwrap();
    git(&tmp, &["add", "."]);
    git(&tmp, &["commit", "-q", "-m", "init"]);
    fs::write(tmp.join("a.txt"), "b\n").unwrap();
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    repo.create_checkpoint("Before discarding changes".into()).unwrap();
    assert!(git_out(&tmp, &["for-each-ref", "refs/otto/"]).contains("refs/otto/checkpoints/"));

    for scope in [LogScope::All, LogScope::Local, LogScope::Current] {
        let log = repo.log(0, 10, scope.clone()).unwrap();
        assert_eq!(log.len(), 1, "{scope:?}");
        assert_eq!(log[0].refs, ["main"]);
    }
    assert!(repo.search_commits("discarding".into(), LogScope::All, 10).unwrap().is_empty());
}

#[test]
fn clone_and_init_give_repositories_that_open() {
    let source = fresh_repo("clone-source");
    fs::write(source.join("a.txt"), "a\n").unwrap();
    git(&source, &["add", "."]);
    git(&source, &["commit", "-q", "-m", "init"]);
    let parent = std::env::temp_dir().join(format!("otto-clone-parent-{}", std::process::id()));
    let _ = fs::remove_dir_all(&parent);

    // The parent folder is created; the clone is named after the source.
    let url = source.display().to_string();
    let path = otto_core::clone_repo(format!(" {url} "), parent.display().to_string()).unwrap();
    assert_eq!(Path::new(&path).file_name(), source.file_name());
    let repo = RepoHandle::open(path.clone()).unwrap();
    assert_eq!(repo.log(0, 10, LogScope::All).unwrap().len(), 1);

    // A taken folder is refused and left alone; an option is not read as one.
    assert!(otto_core::clone_repo(url, parent.display().to_string()).is_err());
    assert!(Path::new(&path).join("a.txt").exists());
    assert!(otto_core::clone_repo("--upload-pack=touch x".into(), parent.display().to_string()).is_err());

    // A new repository has no commits yet, and everything the window reads must cope with that.
    let fresh = parent.join("fresh");
    fs::create_dir_all(&fresh).unwrap();
    fs::write(fresh.join("b.txt"), "b\n").unwrap();
    otto_core::init_repo(fresh.display().to_string()).unwrap();
    let repo = RepoHandle::open(fresh.display().to_string()).unwrap();
    assert_eq!(repo.status().unwrap(), [row("b.txt", Untracked, false)]);
    assert!(!repo.head_name().unwrap().is_empty());
    assert!(repo.log(0, 10, LogScope::All).unwrap().is_empty());
    assert!(repo.branches().unwrap().iter().all(|b| !b.remote));
    git(&fresh, &["config", "user.name", "t"]);
    git(&fresh, &["config", "user.email", "t@t"]);
    repo.stage(vec!["b.txt".into()]).unwrap();
    repo.commit("first".into(), false).unwrap();
    assert_eq!(repo.log(0, 10, LogScope::All).unwrap().len(), 1);
}

#[test]
fn stash_lists_applies_drops_and_undoes() {
    let tmp = fresh_repo("stash");
    git(&tmp, &["config", "user.name", "t"]);
    git(&tmp, &["config", "user.email", "t@t"]);
    for f in ["a.txt", "b.txt"] {
        fs::write(tmp.join(f), "1\n2\n3\n").unwrap();
    }
    git(&tmp, &["add", "."]);
    git(&tmp, &["commit", "-q", "-m", "init"]);
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let read = |f: &str| fs::read_to_string(tmp.join(f)).unwrap_or_default();
    let dirty = || {
        fs::write(tmp.join("a.txt"), "1\n2\n3\nstaged\n").unwrap();
        git(&tmp, &["add", "a.txt"]);
        fs::write(tmp.join("b.txt"), "0\n1\n2\n3\n").unwrap();
        fs::write(tmp.join("new.txt"), "new\n").unwrap();
    };
    let changes = || repo.status().unwrap().into_iter().map(|r| (r.path, r.staged)).collect::<Vec<_>>();

    assert!(repo.stashes().unwrap().is_empty());
    assert!(repo.stash("nothing".into(), vec![]).is_err(), "nothing to stash is said, not ignored");

    // Everything goes, untracked files included; undo brings it back, staged parts staged.
    dirty();
    let before = changes();
    repo.stash("half done: login".into(), vec![]).unwrap();
    assert!(changes().is_empty() && !tmp.join("new.txt").exists());
    let list = repo.stashes().unwrap();
    assert_eq!((list.len(), list[0].message.as_str(), list[0].branch.as_str()), (1, "half done: login", "main"));
    repo.undo().unwrap();
    assert_eq!(changes(), before);
    assert!(repo.stashes().unwrap().is_empty());

    // Its files and diffs can be read, the untracked one too, and it stays out of the history.
    repo.stash(String::new(), vec![]).unwrap();
    let s = repo.stashes().unwrap().remove(0);
    assert!(s.message.contains("init"), "git's own words when there is no message: {}", s.message);
    let files = repo.stash_files(s.id.clone()).unwrap();
    assert_eq!(files.iter().map(|f| f.path.as_str()).collect::<Vec<_>>(), ["a.txt", "b.txt", "new.txt"]);
    for f in files {
        assert_eq!(repo.stash_file_diff(s.id.clone(), f).unwrap().hunks.len(), 1);
    }
    assert_eq!(repo.log(0, 10, LogScope::All).unwrap().len(), 1);

    // Apply keeps the stash, undo takes the changes away again (the new file as well).
    repo.apply_stash(s.id.clone(), false).unwrap();
    assert_eq!(changes(), before);
    assert_eq!(repo.stashes().unwrap().len(), 1);
    repo.undo().unwrap();
    assert!(changes().is_empty() && !tmp.join("new.txt").exists());

    // Pop removes it; undo puts both back as they were.
    repo.apply_stash(s.id.clone(), true).unwrap();
    assert_eq!(changes(), before);
    assert!(repo.stashes().unwrap().is_empty());
    repo.undo().unwrap();
    assert!(changes().is_empty());
    assert_eq!(repo.stashes().unwrap()[0].id, s.id);

    // Delete, and undo it.
    repo.drop_stash(s.id.clone()).unwrap();
    assert!(repo.stashes().unwrap().is_empty());
    repo.undo().unwrap();
    assert_eq!(repo.stashes().unwrap()[0].message, s.message);

    // A conflict leaves markers to resolve and never loses the stash, even on pop.
    fs::write(tmp.join("b.txt"), "other\n1\n2\n3\n").unwrap();
    git(&tmp, &["commit", "-q", "-am", "clash"]);
    repo.apply_stash(s.id.clone(), true).unwrap();
    assert!(read("b.txt").contains("<<<<<<<"));
    assert!(repo.status().unwrap().iter().any(|r| r.path == "b.txt" && r.kind == Conflicted));
    assert_eq!(repo.stashes().unwrap().len(), 1);
    repo.undo().unwrap();
    assert_eq!(read("b.txt"), "other\n1\n2\n3\n");

    // Only some files; the older stash is still found by id behind the newer one.
    repo.drop_stash(s.id).unwrap();
    dirty();
    repo.stash("only new".into(), vec!["new.txt".into()]).unwrap();
    assert_eq!(changes().len(), 2);
    repo.stash("the rest".into(), vec![]).unwrap();
    let list = repo.stashes().unwrap();
    assert_eq!(list.iter().map(|s| s.message.as_str()).collect::<Vec<_>>(), ["the rest", "only new"]);
    repo.apply_stash(list[1].id.clone(), true).unwrap();
    assert_eq!((read("new.txt").as_str(), repo.stashes().unwrap().len()), ("new\n", 1));

    // Undoing a stash made under a newer one from elsewhere must not pop the wrong one.
    repo.stash("mine".into(), vec![]).unwrap();
    fs::write(tmp.join("a.txt"), "terminal\n").unwrap();
    git(&tmp, &["stash", "-q"]);
    assert!(repo.undo().is_err());
    assert_eq!(repo.stashes().unwrap().len(), 3);
}

/// `conflicting_repo`-like setup without an operation: main and `other` change the same line of f.
fn two_sides(name: &str) -> std::path::PathBuf {
    let tmp = fresh_repo(name);
    git(&tmp, &["config", "user.name", "t"]);
    git(&tmp, &["config", "user.email", "t@t"]);
    fs::write(tmp.join("f"), "1\n2\n3\n").unwrap();
    git(&tmp, &["add", "."]);
    git(&tmp, &["commit", "-q", "-m", "base"]);
    git(&tmp, &["switch", "-q", "-c", "other"]);
    fs::write(tmp.join("f"), "1\nother\n3\n").unwrap();
    git(&tmp, &["commit", "-q", "-am", "other"]);
    git(&tmp, &["switch", "-q", "main"]);
    fs::write(tmp.join("f"), "1\nmain\n3\n").unwrap();
    git(&tmp, &["commit", "-q", "-am", "main"]);
    tmp
}

#[test]
fn undo_refuses_when_head_moved_elsewhere() {
    let tmp = two_sides("undo-moved");
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let tip = |r: &str| git_out(&tmp, &["rev-parse", r]);
    fs::write(tmp.join("f"), "mine\n").unwrap();
    repo.stage(vec!["f".into()]).unwrap();
    repo.commit("mine".into(), false).unwrap();
    let (main, other) = (tip("main"), tip("other"));

    // A terminal switched branches: other must not move. Back on main, the same undo works.
    git(&tmp, &["switch", "-q", "other"]);
    assert!(repo.undo().unwrap_err().to_string().contains("main"));
    assert_eq!((tip("main"), tip("other")), (main, other));
    git(&tmp, &["switch", "-q", "main"]);
    assert_eq!(repo.undo().unwrap(), "Commit");

    // An agent committed on top: its commit stays, and older entries are reachable again.
    repo.commit("mine".into(), false).unwrap();
    git(&tmp, &["commit", "-q", "--allow-empty", "-m", "agent"]);
    let agent = tip("main");
    assert!(repo.undo().is_err());
    assert_eq!(tip("main"), agent);
    assert_eq!(repo.undo_label().as_deref(), Some("Stage"));

    // Getting discarded work back doesn't depend on where HEAD is.
    fs::write(tmp.join("f"), "precious\n").unwrap();
    repo.discard(vec![row("f", Modified, false)]).unwrap();
    git(&tmp, &["commit", "-q", "--allow-empty", "-m", "agent 2"]);
    repo.undo().unwrap();
    assert_eq!(fs::read_to_string(tmp.join("f")).unwrap(), "precious\n");
}

#[test]
#[cfg(unix)]
fn failures_during_a_merge_are_reported() {
    use std::os::unix::fs::PermissionsExt;
    let tmp = two_sides("merge-hook");
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    repo.merge("other".into()).unwrap();
    assert!(repo.merge("other".into()).is_err(), "a second merge can't start");
    repo.resolve_regions("f".into(), vec!["both\n".into()]).unwrap();

    let hook = tmp.join(".git/hooks/pre-commit");
    fs::write(&hook, "#!/bin/sh\necho lint failed >&2\nexit 1\n").unwrap();
    fs::set_permissions(&hook, fs::Permissions::from_mode(0o755)).unwrap();
    let e = repo.continue_operation().unwrap_err().to_string();
    assert!(e.contains("lint failed"), "{e}");
    assert!(repo.operation_state().unwrap().is_some());

    fs::remove_file(&hook).unwrap();
    repo.continue_operation().unwrap();
    assert!(!git_out(&tmp, &["log", "-1", "--format=%B"]).contains('#'), "no '# Conflicts:' left in the message");
}

#[test]
fn conflicts_without_an_operation_can_be_resolved() {
    let tmp = two_sides("stash-conflict");
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let read = || fs::read_to_string(tmp.join("f")).unwrap();
    fs::write(tmp.join("f"), "1\nstashed\n3\n").unwrap();
    repo.stash("mine".into(), vec![]).unwrap();
    fs::write(tmp.join("f"), "1\nnewer\n3\n").unwrap();
    git(&tmp, &["commit", "-q", "-am", "newer"]);
    let id = repo.stashes().unwrap()[0].id.clone();
    repo.apply_stash(id, true).unwrap();
    assert!(repo.operation_state().unwrap().is_none());

    repo.resolve_regions("f".into(), vec!["both\n".into()]).unwrap();
    assert_eq!(read(), "1\nboth\n3\n");
    assert!(repo.status().unwrap().iter().all(|r| r.kind != Conflicted));
    repo.undo().unwrap();
    assert!(read().contains("<<<<<<<"), "undo brings the conflict back");
    repo.resolve_side("f".into(), otto_core::Side::Theirs).unwrap();
    assert_eq!(read(), "1\nstashed\n3\n");
    assert!(repo.mark_resolved("f".into()).is_err(), "nothing left to resolve");
}

#[test]
fn hunks_in_crlf_files() {
    let tmp = fresh_repo("crlf");
    git(&tmp, &["config", "core.autocrlf", "false"]);
    fs::write(tmp.join("f"), "a\r\nb\r\nc\r\n").unwrap();
    git(&tmp, &["add", "."]);
    git(&tmp, &["commit", "-q", "-m", "init"]);
    fs::write(tmp.join("f"), "a\r\nB\r\nc\r\n").unwrap();
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let r = repo.status().unwrap().remove(0);
    let hunk = repo.diff_file(r.clone()).unwrap().hunks.remove(0);
    assert!(hunk.lines.iter().all(|l| !l.text.contains('\r')), "not shown");
    repo.apply_hunk(r.clone(), hunk.clone(), None, otto_core::HunkAction::Stage).unwrap();
    assert_eq!(git_out(&tmp, &["show", ":f"]), "a\r\nB\r\nc\r\n");
    repo.undo().unwrap();
    repo.apply_hunk(r, hunk, None, otto_core::HunkAction::Discard).unwrap();
    assert_eq!(fs::read_to_string(tmp.join("f")).unwrap(), "a\r\nb\r\nc\r\n");
}

#[test]
fn a_file_change_that_cannot_apply_is_an_error() {
    let tmp = two_sides("apply-dirty");
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    fs::write(tmp.join("f"), "1\nlocal\n3\n").unwrap();
    let id = git_out(&tmp, &["rev-parse", "other"]).trim().to_string();
    assert!(repo.apply_file_change(id, "f".into(), None).is_err());
    assert_eq!(fs::read_to_string(tmp.join("f")).unwrap(), "1\nlocal\n3\n");
    assert_eq!(repo.undo_label(), None);
}

#[test]
fn a_renamed_secret_stays_away_from_the_agent() {
    let tmp = fresh_repo("ai-rename");
    fs::write(tmp.join(".env"), "A=1\nB=2\nC=3\nTOKEN=x\n").unwrap();
    git(&tmp, &["add", "."]);
    git(&tmp, &["commit", "-q", "-m", "init"]);
    git(&tmp, &["mv", ".env", "settings.txt"]);
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let e = repo.suggest_commit_message(otto_core::AgentKind::Custom { command: "/nonexistent".into() }, Default::default()).unwrap_err();
    assert!(e.to_string().contains("excluded from AI"), "{e}");
}
