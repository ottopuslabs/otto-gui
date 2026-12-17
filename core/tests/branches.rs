//! Renaming branches, and deleting them on a remote: a bare repository next to the clone.

use std::{
    fs,
    path::{Path, PathBuf},
    process::Command,
    sync::Arc,
};

use otto_core::{BranchRow, RepoHandle};

fn git(dir: &Path, args: &[&str]) {
    assert!(Command::new("git").args(args).current_dir(dir).status().unwrap().success(), "git {args:?} failed");
}

fn git_out(dir: &Path, args: &[&str]) -> String {
    String::from_utf8(Command::new("git").args(args).current_dir(dir).output().unwrap().stdout).unwrap().trim().to_string()
}

fn commit(dir: &Path, msg: &str) -> String {
    git(dir, &["commit", "-q", "--allow-empty", "-m", msg]);
    git_out(dir, &["rev-parse", "HEAD"])
}

/// A clone on `main`, with `feat` one commit ahead of it, both pushed to the bare `origin`.
struct Fixture {
    base: PathBuf,
    origin: PathBuf,
    dir: PathBuf,
    repo: Arc<RepoHandle>,
}

impl Fixture {
    fn new(name: &str) -> Self {
        let base = std::env::temp_dir().join(format!("otto-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&base);
        fs::create_dir_all(&base).unwrap();
        let (origin, dir) = (base.join("origin.git"), base.join("clone"));
        // reftable: "Feat" and "feat" are two branches there, like on a server, whatever this disk thinks.
        git(&base, &["init", "-q", "--bare", "--ref-format=reftable", "-b", "main", "origin.git"]);
        git(&base, &["init", "-q", "-b", "main", "clone"]);
        for kv in [["user.name", "t"], ["user.email", "t@t"], ["commit.gpgsign", "false"]] {
            git(&dir, &["config", kv[0], kv[1]]);
        }
        git(&dir, &["remote", "add", "origin", origin.to_str().unwrap()]);
        commit(&dir, "init");
        git(&dir, &["switch", "-q", "-c", "feat"]);
        commit(&dir, "feat");
        git(&dir, &["push", "-q", "-u", "origin", "main", "feat"]);
        git(&dir, &["switch", "-q", "main"]);
        let repo = RepoHandle::open(dir.display().to_string()).unwrap();
        Self { base, origin, dir, repo }
    }

    fn row(&self, name: &str) -> Option<BranchRow> {
        self.repo.branches().unwrap().into_iter().find(|b| b.name == name)
    }

    fn upstream(&self, name: &str) -> Option<String> {
        self.row(name).unwrap_or_else(|| panic!("no branch {name}")).upstream
    }

    /// The commit of a branch on the remote; empty when there is none.
    fn on_origin(&self, name: &str) -> String {
        git_out(&self.origin, &["for-each-ref", "--format=%(objectname)", &format!("refs/heads/{name}")])
    }

    /// Somebody else pushes to `feat`.
    fn move_feat_on_origin(&self) -> String {
        let tree = git_out(&self.origin, &["rev-parse", "feat^{tree}"]);
        let id = git_out(&self.origin, &["-c", "user.name=o", "-c", "user.email=o@o", "commit-tree", "-p", "feat", "-m", "theirs", &tree]);
        git(&self.origin, &["update-ref", "refs/heads/feat", &id]);
        id
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.base);
    }
}

fn s(v: &str) -> String {
    v.into()
}

#[test]
fn rename_keeps_the_upstream_and_undoes() {
    let f = Fixture::new("rename");
    f.repo.rename_branch(s("feat"), s("topic/new"), false).unwrap();
    assert!(f.row("feat").is_none());
    assert_eq!(f.upstream("topic/new").as_deref(), Some("origin/feat"));
    assert!(!f.on_origin("feat").is_empty() && f.on_origin("topic/new").is_empty(), "the remote is left alone");

    // Renamed by name, so it doesn't matter that HEAD is elsewhere by now.
    commit(&f.dir, "on main");
    assert_eq!(f.repo.undo().unwrap(), "Rename feat to topic/new");
    assert!(f.row("topic/new").is_none());
    assert_eq!(f.upstream("feat").as_deref(), Some("origin/feat"));

    // git's own words for names it doesn't take; nothing is recorded, and "-f" is a name, not an option.
    for (name, why) in [("a b", "not a valid branch name"), ("-f", "not a valid branch name"), ("main", "already exists")] {
        let e = f.repo.rename_branch(s("feat"), s(name), false).unwrap_err().to_string();
        assert!(e.contains(why), "{e}");
    }
    assert_eq!(f.repo.undo_label(), None);
}

#[test]
fn rename_the_checked_out_branch_and_undo_through_it() {
    let f = Fixture::new("rename-head");
    f.repo.checkout(s("feat"), false).unwrap();
    fs::write(f.dir.join("a"), "a").unwrap();
    f.repo.stage(vec![s("a")]).unwrap();
    let before = git_out(&f.dir, &["rev-parse", "feat"]);
    f.repo.commit(s("mine"), false).unwrap();
    f.repo.rename_branch(s("feat"), s("topic"), false).unwrap();
    assert_eq!(f.repo.head_name().unwrap(), "topic");
    assert_eq!((f.row("topic").unwrap().ahead, f.upstream("topic").as_deref()), (1, Some("origin/feat")));

    // The rename first, then what was done under the old name.
    for op in ["Rename feat to topic", "Commit", "Stage", "Checkout feat"] {
        assert_eq!(f.repo.undo().unwrap(), op);
    }
    assert_eq!(f.repo.head_name().unwrap(), "main");
    assert_eq!(f.row("feat").unwrap().id, before);
}

#[test]
fn undo_after_a_rename_elsewhere_touches_no_other_branch() {
    let f = Fixture::new("rename-elsewhere");
    f.repo.checkout(s("feat"), false).unwrap();
    fs::write(f.dir.join("a"), "a").unwrap();
    f.repo.stage(vec![s("a")]).unwrap();
    f.repo.commit(s("mine"), false).unwrap();
    let tip = git_out(&f.dir, &["rev-parse", "feat"]);
    git(&f.dir, &["branch", "-m", "feat", "topic"]); // in a terminal
    let e = f.repo.undo().unwrap_err().to_string();
    assert!(e.contains("feat") && e.contains("renamed or deleted"), "{e}");
    assert_eq!(f.row("topic").unwrap().id, tip);
    git(&f.dir, &["branch", "-m", "topic", "feat"]);
    assert_eq!(f.repo.undo().unwrap(), "Commit", "still there once the branch has its name back");

    // The old name is taken by now: the rename can't be undone, and the new owner isn't overwritten.
    f.repo.rename_branch(s("feat"), s("topic"), false).unwrap();
    git(&f.dir, &["branch", "feat", "main"]);
    let e = f.repo.undo().unwrap_err().to_string();
    assert!(e.contains("already exists"), "{e}");
    assert_eq!(f.row("feat").unwrap().id, git_out(&f.dir, &["rev-parse", "main"]));
    assert_eq!(f.repo.head_name().unwrap(), "topic");
}

#[test]
fn rename_changing_only_the_case() {
    let f = Fixture::new("rename-case");
    f.repo.rename_branch(s("feat"), s("Feat"), false).unwrap();
    assert!(f.row("feat").is_none());
    assert_eq!(f.upstream("Feat").as_deref(), Some("origin/feat"));
    f.repo.undo().unwrap();
    assert!(f.row("Feat").is_none());
    // Not a way to overwrite a branch that only looks alike.
    git(&f.dir, &["branch", "Topic"]);
    if git_out(&f.dir, &["rev-parse", "-q", "--verify", "refs/heads/topic"]).is_empty() {
        return; // a case-sensitive disk: "topic" would be a branch of its own
    }
    assert!(f.repo.rename_branch(s("feat"), s("topic"), false).unwrap_err().to_string().contains("already exists"));

    // On the remote too: the branch there isn't lost from sight when the old name goes.
    f.repo.rename_branch(s("feat"), s("Feat"), true).unwrap();
    assert_eq!(f.upstream("Feat").as_deref(), Some("origin/Feat"));
    assert!(!f.row("Feat").unwrap().gone);
    assert!(f.on_origin("feat").is_empty() && !f.on_origin("Feat").is_empty());
}

#[test]
fn rename_on_the_remote_too() {
    let f = Fixture::new("rename-remote");
    let pushed = f.on_origin("feat");
    f.repo.checkout(s("feat"), false).unwrap();
    commit(&f.dir, "not pushed");
    f.repo.rename_branch(s("feat"), s("topic"), true).unwrap();
    assert_eq!(f.on_origin("topic"), pushed, "a rename doesn't publish anything");
    assert!(f.on_origin("feat").is_empty() && f.row("origin/feat").is_none());
    let topic = f.row("topic").unwrap();
    assert_eq!((topic.upstream.as_deref(), topic.ahead, topic.gone), (Some("origin/topic"), 1, false));
    assert_eq!(f.repo.undo_label(), None, "like a push");

    // The name is taken on the remote: nothing changes on either side.
    git(&f.origin, &["branch", "taken", "main"]);
    let e = f.repo.rename_branch(s("topic"), s("taken"), true).unwrap_err().to_string();
    assert!(e.contains("origin already has a branch named taken"), "{e}");
    assert_eq!((f.on_origin("taken"), f.on_origin("topic")), (f.on_origin("main"), pushed));
    assert_eq!(f.upstream("topic").as_deref(), Some("origin/topic"));
    assert!(f.row("taken").is_none());
}

#[test]
fn rename_on_a_remote_that_keeps_the_old_name() {
    let f = Fixture::new("rename-refused");
    git(&f.origin, &["config", "receive.denyDeletes", "true"]);
    let id = f.on_origin("feat");
    let e = f.repo.rename_branch(s("feat"), s("topic"), true).unwrap_err().to_string();
    assert!(e.contains("origin/feat is still there") && e.contains("deletion prohibited"), "{e}");
    assert_eq!((f.on_origin("feat"), f.on_origin("topic")), (id.clone(), id));
    assert_eq!(f.upstream("topic").as_deref(), Some("origin/topic"));
    assert_eq!(f.repo.undo_label(), None);
}

#[test]
fn delete_on_the_remote() {
    let f = Fixture::new("delete-remote");
    // A remote whose name has a slash.
    git(&f.dir, &["remote", "add", "team/x", f.origin.to_str().unwrap()]);
    git(&f.dir, &["push", "-q", "team/x", "feat:a/b"]);
    f.repo.delete_remote_branch(s("team/x/a/b")).unwrap();
    assert!(f.on_origin("a/b").is_empty() && f.row("team/x/a/b").is_none());
    assert_eq!(f.repo.undo_label(), None, "not undoable, like a push");

    let theirs = f.move_feat_on_origin();
    let e = f.repo.delete_remote_branch(s("origin/feat")).unwrap_err().to_string();
    assert!(e.contains("since the last fetch"), "{e}");
    assert_eq!(f.on_origin("feat"), theirs);

    f.repo.fetch().unwrap();
    git(&f.origin, &["config", "receive.denyDeletes", "true"]);
    let e = f.repo.delete_remote_branch(s("origin/feat")).unwrap_err().to_string();
    assert!(e.contains("denying ref deletion"), "{e}");
    git(&f.origin, &["config", "receive.denyDeletes", "false"]);
    f.repo.delete_remote_branch(s("origin/feat")).unwrap();
    assert!(f.on_origin("feat").is_empty());
    assert!(f.row("feat").unwrap().gone, "the local branch stays");
}

#[test]
fn delete_a_branch_here_and_on_the_remote() {
    let f = Fixture::new("delete-both");
    let id = f.on_origin("feat");
    // It is merged into its upstream, which is all git asks for, but that one goes as well.
    let e = f.repo.delete_branch_and_upstream(s("feat"), false).unwrap_err().to_string();
    assert!(e.contains("not fully merged"), "{e}");
    assert!(f.row("feat").is_some() && f.on_origin("feat") == id);

    f.repo.delete_branch_and_upstream(s("feat"), true).unwrap();
    assert!(f.row("feat").is_none() && f.on_origin("feat").is_empty());
    assert_eq!(f.repo.undo().unwrap(), "Delete Branch feat");
    assert_eq!(f.row("feat").unwrap().id, id, "the local branch comes back");
    assert_eq!(f.repo.undo_label(), None, "the remote one doesn't");

    // Refused by the remote: gone here only, and it says so.
    git(&f.dir, &["push", "-q", "-u", "origin", "feat"]);
    f.move_feat_on_origin();
    let e = f.repo.delete_branch_and_upstream(s("feat"), true).unwrap_err().to_string();
    assert!(e.contains("feat was deleted here") && e.contains("since the last fetch"), "{e}");
    assert!(f.row("feat").is_none() && !f.on_origin("feat").is_empty());
    f.repo.undo().unwrap();
    assert_eq!(f.row("feat").unwrap().id, id);

    let e = f.repo.delete_branch_and_upstream(s("feat"), true).unwrap_err().to_string();
    assert!(e.contains("no branch on a remote"), "{e}");
}
