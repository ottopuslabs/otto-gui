//! Rebuilding a test pool: what goes in, building it, and replacing the old one.

mod common;

use std::{fs, path::PathBuf, process::Command, sync::Arc};

use common::{fresh_repo, git_out};
use otto_core::{CoreError, PoolChoice, PoolItem, PoolItemKind, PoolPlan, PoolReason, PoolStep, RepoHandle, StopSignal};

/// A repository whose clock moves an hour with each command, so that every commit has its own time.
struct Fixture {
    dir: PathBuf,
    hour: std::cell::Cell<i64>,
}

const START: i64 = 1_780_000_000;

impl Fixture {
    /// `main` with one commit, and `pool` at it.
    fn new(name: &str) -> Self {
        let f = Self { dir: fresh_repo(&format!("pool-{name}")), hour: Default::default() };
        f.commit("base", "base\n", "init");
        f.git(&["branch", "pool"]);
        f
    }

    fn git(&self, args: &[&str]) {
        self.hour.set(self.hour.get() + 1);
        let time = format!("{} +0000", START + self.hour.get() * 3600);
        let out = Command::new("git").args(args).current_dir(&self.dir).env("GIT_AUTHOR_DATE", &time).env("GIT_COMMITTER_DATE", &time).env("GIT_EDITOR", "true").output().unwrap();
        assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
    }

    fn commit(&self, file: &str, content: &str, msg: &str) {
        fs::write(self.dir.join(file), content).unwrap();
        self.git(&["add", "--", file]);
        self.git(&["commit", "-q", "-m", msg]);
    }

    /// `name` from main with a commit for each of `files`; ends on main.
    fn branch(&self, name: &str, files: &[&str]) {
        self.git(&["switch", "-q", "-c", name, "main"]);
        for f in files {
            self.commit(f, &format!("{f} of {name}\n"), &format!("add {f}"));
        }
        self.git(&["switch", "-q", "main"]);
    }

    fn merge(&self, from: &str, into: &str) {
        self.git(&["switch", "-q", into]);
        self.git(&["merge", "-q", "--no-ff", "--no-edit", from]);
        self.git(&["switch", "-q", "main"]);
    }

    fn id(&self, rev: &str) -> String {
        git_out(&self.dir, &["rev-parse", &format!("{rev}^{{commit}}")]).trim().into()
    }


    fn open(&self) -> Arc<RepoHandle> {
        RepoHandle::open(self.dir.display().to_string()).unwrap()
    }

    fn plan(&self) -> PoolPlan {
        let plan = self.open().pool_plan("refs/heads/pool".into(), "refs/tags/v1".into(), stop()).unwrap();
        // Every commit the release doesn't have is in one item, and in one only.
        let mut listed: Vec<&str> = plan.items.iter().flat_map(|i| i.commits.iter().map(String::as_str)).collect();
        listed.sort();
        let out = git_out(&self.dir, &["rev-list", "pool", "^v1"]);
        let mut all: Vec<&str> = out.lines().filter(|c| !git_out(&self.dir, &["show", "-s", "--format=%s", c]).starts_with("Merge branch 'pool' of ")).collect();
        all.sort();
        assert_eq!(listed, all);
        plan
    }

    /// Ships main as the release.
    fn release(&self) {
        self.git(&["tag", "v1", "main"]);
    }

    /// Builds with everything git would carry over, which must not conflict. Returns the worktree.
    fn build(&self, plan: &PoolPlan) -> (Arc<RepoHandle>, String) {
        let path = self.open().start_pool(plan.clone(), stop()).unwrap();
        let there = RepoHandle::open(path.clone()).unwrap();
        for item in plan.items.iter().filter(|i| i.choice == PoolChoice::CarryOver) {
            assert_eq!(there.add_to_pool(item.clone(), false, "pool".into(), stop()).unwrap(), PoolStep::Done, "{}", item.name);
        }
        (there, path)
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.dir);
        let _ = fs::remove_dir_all(format!("{}.worktrees", self.dir.display()));
        let _ = fs::remove_dir_all(format!("{}.remote", self.dir.display()));
    }
}

fn stop() -> Arc<StopSignal> {
    Arc::new(StopSignal::new())
}

fn item<'a>(plan: &'a PoolPlan, name: &str) -> &'a PoolItem {
    plan.items.iter().find(|i| i.name == name).unwrap_or_else(|| panic!("no {name} in {:?}", plan.items))
}

fn code(e: CoreError) -> String {
    match e {
        CoreError::Coded { code, .. } => code,
        e => panic!("{e}"),
    }
}

fn head(path: &str) -> String {
    git_out(path.as_ref(), &["rev-parse", "HEAD"]).trim().into()
}

#[test]
fn everything_in_the_pool_is_in_one_list() {
    let f = Fixture::new("lists");
    f.branch("feature/shipped", &["a"]);
    f.branch("feature/squashed", &["b", "c"]);
    f.branch("feature/open", &["d"]);
    f.branch("feature/reverted", &["e"]);
    f.branch("feature/again", &["g"]);
    for b in ["shipped", "squashed", "open", "reverted", "again"] {
        f.merge(&format!("feature/{b}"), "pool");
    }
    f.git(&["switch", "-q", "pool"]);
    f.git(&["revert", "--no-edit", "-m", "1", "HEAD~1"]);
    f.git(&["revert", "--no-edit", "-m", "1", "HEAD~1"]);
    f.git(&["revert", "--no-edit", "HEAD"]); // "again" is back
    f.commit("env", "test\n", "point at the test server");
    f.git(&["switch", "-q", "main"]);
    f.merge("feature/shipped", "main");
    f.git(&["merge", "-q", "--squash", "feature/squashed"]);
    f.git(&["commit", "-q", "-m", "Squashed (#2)"]);
    f.release();

    let plan = f.plan();
    let found: Vec<(&str, PoolChoice, PoolReason)> = plan.items.iter().map(|i| (i.name.as_str(), i.choice, i.reason)).collect();
    assert_eq!(
        found,
        [
            ("feature/shipped", PoolChoice::LeaveOut, PoolReason::Released),
            ("feature/squashed", PoolChoice::LeaveOut, PoolReason::SameChanges),
            ("feature/open", PoolChoice::CarryOver, PoolReason::NotReleased),
            ("feature/reverted", PoolChoice::LeaveOut, PoolReason::Reverted),
            ("feature/again", PoolChoice::CarryOver, PoolReason::NotReleased),
            ("point at the test server", PoolChoice::Decide, PoolReason::Direct),
        ]
    );
    let direct = item(&plan, "point at the test server");
    assert_eq!((direct.kind, direct.unsure, item(&plan, "feature/open").unsure), (PoolItemKind::Commit, true, false));
    assert_eq!((plan.branch.as_str(), plan.remote.as_deref()), ("pool", None));
    assert_eq!(item(&plan, "feature/squashed").subjects, ["add c", "add b"]);
}

#[test]
fn a_branch_that_went_on() {
    let f = Fixture::new("went-on");
    f.branch("feature/a", &["a"]);
    f.git(&["switch", "-q", "-c", "feature/b", "main"]);
    f.commit("b", "b\n", "b");
    f.merge("feature/b", "pool");
    f.merge("feature/a", "pool");
    let tested = f.id("feature/b");
    f.git(&["switch", "-q", "feature/b"]);
    f.commit("b2", "b\n", "b2");
    f.git(&["switch", "-q", "main"]);
    f.release();
    let plan = f.plan();
    let b = item(&plan, "feature/b");
    assert_eq!((&b.id, b.newest.clone(), b.newer, b.rewritten), (&tested, Some(f.id("feature/b")), 1, false));
    assert!(b.brings.is_empty() && item(&plan, "feature/a").newest.is_none());
}

#[test]
fn a_branch_built_on_one_that_was_merged_first() {
    let f = Fixture::new("stacked");
    f.branch("feature/a", &["a"]);
    f.merge("feature/a", "pool");
    f.git(&["switch", "-q", "-c", "feature/b", "feature/a"]);
    f.commit("b", "b\n", "b");
    f.merge("feature/b", "pool");
    f.git(&["branch", "-q", "-D", "feature/a"]);
    f.release();
    let plan = f.plan();
    assert_eq!((item(&plan, "feature/a").choice, item(&plan, "feature/a").newest.clone()), (PoolChoice::CarryOver, None), "deleted, still known");
    assert_eq!(item(&plan, "feature/b").brings, ["feature/a"]);
}

#[test]
fn a_pull_into_the_pool_hides_nothing() {
    let f = Fixture::new("pull");
    f.branch("feature/a", &["a"]);
    f.branch("feature/b", &["b"]);
    f.merge("feature/a", "pool");
    f.git(&["switch", "-q", "-c", "other", "pool~1"]);
    f.git(&["merge", "-q", "--no-ff", "-m", "Merge branch 'feature/b' into pool", "feature/b"]);
    f.git(&["merge", "-q", "--no-ff", "-m", "Merge branch 'pool' of example.com:x into pool", "pool"]);
    f.git(&["branch", "-q", "-f", "pool", "other"]);
    f.git(&["switch", "-q", "main"]);
    f.git(&["branch", "-q", "-D", "other"]);
    f.release();
    let plan = f.plan();
    assert_eq!(plan.items.iter().map(|i| (i.name.as_str(), i.choice)).collect::<Vec<_>>(), [("feature/a", PoolChoice::CarryOver), ("feature/b", PoolChoice::CarryOver)]);
}

#[test]
fn builds_beside_the_users_work_and_replaces_the_pool() {
    let f = Fixture::new("build");
    f.branch("feature/a", &["a"]);
    f.branch("feature/b", &["b"]);
    f.merge("feature/a", "pool");
    f.merge("feature/b", "pool");
    f.merge("feature/a", "main");
    f.release();
    fs::write(f.dir.join("base"), "not committed\n").unwrap();
    // Hooks that would fail in a worktree without what they need.
    let hook = f.dir.join(".git/hooks/pre-merge-commit");
    fs::write(&hook, "#!/bin/sh\nexit 1\n").unwrap();
    #[cfg(unix)]
    fs::set_permissions(&hook, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();

    let (repo, plan) = (f.open(), f.plan());
    let old = f.id("pool");
    let (there, path) = f.build(&plan);
    assert_eq!(there.add_to_pool(item(&plan, "feature/a").clone(), false, "pool".into(), stop()).unwrap(), PoolStep::Nothing);
    let new = head(&path);
    assert_eq!(f.id("pool"), old, "untouched while it builds");
    assert!(repo.compare_commits(old.clone(), new.clone()).unwrap().is_empty());
    assert_eq!(git_out(&f.dir, &["log", "-1", "--format=%s", &new]).trim(), "Merge branch 'feature/b' into pool");

    let done = repo.replace_pool(plan.clone(), new.clone(), "backup/pool".into()).unwrap();
    assert_eq!((done.branch.as_str(), done.backup.as_str()), ("pool", "backup/pool"));
    assert_eq!((f.id("pool"), f.id("backup/pool")), (new.clone(), old.clone()));
    repo.end_pool(path.clone()).unwrap();
    assert_eq!(repo.worktrees().unwrap().len(), 1);
    assert_eq!(fs::read_to_string(f.dir.join("base")).unwrap(), "not committed\n");
    assert_eq!(code(repo.replace_pool(plan, new, "backup/pool".into()).unwrap_err()), "pool_moved");

    assert_eq!(repo.undo().unwrap(), "Replace Pool");
    assert_eq!(f.id("pool"), old);
    assert!(git_out(&f.dir, &["branch", "--list", "backup/*"]).is_empty());
}

#[test]
fn a_pool_that_is_checked_out_is_left_alone() {
    let f = Fixture::new("checked-out");
    f.branch("feature/a", &["a"]);
    f.merge("feature/a", "pool");
    f.release();
    let plan = f.plan();
    f.git(&["switch", "-q", "pool"]);
    let e = f.open().replace_pool(plan, f.id("main"), "backup/pool".into()).unwrap_err();
    assert_eq!(code(e), "pool_checked_out");
    assert!(git_out(&f.dir, &["branch", "--list", "backup/*"]).is_empty());
}

#[test]
fn a_conflict_is_offered_the_old_pools_resolution() {
    let f = Fixture::new("conflict");
    f.commit("f", "top\nx\nbottom\n", "f");
    f.git(&["branch", "-q", "-f", "pool", "main"]);
    for (name, text) in [("feature/a", "a"), ("feature/b", "b")] {
        f.git(&["switch", "-q", "-c", name, "main"]);
        f.commit("f", &format!("top\n{text}\nbottom\n"), text);
    }
    f.merge("feature/a", "pool");
    f.git(&["switch", "-q", "pool"]);
    assert!(!Command::new("git").args(["merge", "-q", "feature/b"]).current_dir(&f.dir).output().unwrap().status.success());
    f.commit("f", "top\na and b\nbottom\n", "Merge branch 'feature/b' into pool");
    f.git(&["switch", "-q", "main"]);
    f.release();

    let (repo, plan) = (f.open(), f.plan());
    let path = repo.start_pool(plan.clone(), stop()).unwrap();
    let there = RepoHandle::open(path.clone()).unwrap();
    let add = |name: &str| there.add_to_pool(item(&plan, name).clone(), false, "pool".into(), stop()).unwrap();
    assert_eq!(add("feature/a"), PoolStep::Done);
    let before = head(&path);
    assert_eq!(add("feature/b"), PoolStep::Conflicts { files: vec!["f".into()] });
    assert_eq!(there.old_pool_resolutions("f".into(), plan.clone()).unwrap(), [Some("a and b\n".to_string())]);
    assert_eq!(code(there.continue_pool().unwrap_err()), "resolve_all_first");

    // Left out after all: as if it had never been tried.
    there.abort_operation().unwrap();
    assert_eq!(head(&path), before);
    add("feature/b");
    there.resolve_regions("f".into(), vec!["a and b\n".into()]).unwrap();
    assert_eq!(there.continue_pool().unwrap(), PoolStep::Done);
    assert!(repo.compare_commits(f.id("pool"), head(&path)).unwrap().is_empty());

    // Stopped here: nothing stays but the old pool.
    repo.end_pool(path.clone()).unwrap();
    assert!(!PathBuf::from(&path).exists());
    assert_eq!(repo.worktrees().unwrap().len(), 1);
}

#[test]
fn commits_made_on_the_pool_are_picked() {
    let f = Fixture::new("direct");
    f.branch("feature/a", &["a"]);
    f.merge("feature/a", "pool");
    f.git(&["switch", "-q", "pool"]);
    f.commit("env", "test\n", "env");
    f.commit("same", "same\n", "same");
    f.git(&["switch", "-q", "main"]);
    f.commit("env", "other\n", "env on main");
    f.release();
    let plan = f.plan();
    let (there, path) = f.build(&plan);
    assert!(item(&plan, "same").brings.is_empty(), "it is picked by itself");
    let add = |name: &str| there.add_to_pool(item(&plan, name).clone(), false, "pool".into(), stop()).unwrap();
    assert_eq!(add("same"), PoolStep::Done);
    assert_eq!(add("same"), PoolStep::Nothing, "there already");
    assert_eq!(add("env"), PoolStep::Conflicts { files: vec!["env".into()] });
    there.resolve_regions("env".into(), vec!["test\n".into()]).unwrap();
    assert_eq!(there.continue_pool().unwrap(), PoolStep::Done);
    assert_eq!(add("same"), PoolStep::Nothing);
    // Resolved to what is there already.
    assert_eq!(fs::read_to_string(format!("{path}/env")).unwrap(), "test\n");
}

#[test]
fn pushes_only_over_the_pool_it_knows() {
    let f = Fixture::new("push");
    let remote = format!("{}.remote", f.dir.display());
    let _ = fs::remove_dir_all(&remote);
    f.branch("feature/a", &["a"]);
    f.merge("feature/a", "pool");
    f.release();
    f.git(&["init", "-q", "--bare", &remote]);
    f.git(&["remote", "add", "origin", &remote]);
    f.git(&["push", "-q", "origin", "main", "pool", "feature/a"]);
    // Only here, and not pushed: it is kept too.
    f.git(&["switch", "-q", "pool"]);
    f.commit("local", "local\n", "local");
    f.git(&["switch", "-q", "main"]);

    let repo = f.open();
    let plan = repo.pool_plan("refs/remotes/origin/pool".into(), "refs/tags/v1".into(), stop()).unwrap();
    assert_eq!((plan.branch.as_str(), plan.remote.as_deref()), ("pool", Some("origin")));
    let (_, path) = f.build(&plan);
    let new = head(&path);
    let local = f.id("pool");
    repo.replace_pool(plan.clone(), new.clone(), "backup/pool".into()).unwrap();
    assert_eq!((f.id("backup/pool"), f.id("backup/pool-local")), (plan.pool_id.clone(), local));

    // Somebody else pushes first.
    let at = |branch: &str| git_out(remote.as_ref(), &["rev-parse", "-q", "--verify", branch]).trim().to_string();
    let main = f.id("main");
    f.git(&["--git-dir", &remote, "update-ref", "refs/heads/pool", &main]);
    assert_eq!(code(repo.push_pool(plan.clone(), new.clone(), None, stop()).unwrap_err()), "pool_moved");
    assert_eq!(at("pool"), main);
    f.git(&["--git-dir", &remote, "update-ref", "refs/heads/pool", &plan.pool_id]);

    f.git(&["--git-dir", &remote, "config", "receive.denyNonFastForwards", "true"]);
    assert_eq!(code(repo.push_pool(plan.clone(), new.clone(), None, stop()).unwrap_err()), "pool_protected");
    assert_eq!(code(repo.push_pool(plan.clone(), new.clone(), Some("main".into()), stop()).unwrap_err()), "pool_moved", "a name that is taken");
    repo.push_pool(plan.clone(), new.clone(), Some("pool-2".into()), stop()).unwrap();
    assert_eq!(at("pool-2"), new);

    f.git(&["--git-dir", &remote, "config", "receive.denyNonFastForwards", "false"]);
    repo.push_pool(plan, new.clone(), None, stop()).unwrap();
    assert_eq!(at("pool"), new);
    assert_eq!(repo.undo_label(), None, "a push can't be undone");
}

#[test]
fn an_undone_pool_is_not_pushed() {
    let f = Fixture::new("undone");
    let remote = format!("{}.remote", f.dir.display());
    let _ = fs::remove_dir_all(&remote);
    f.branch("feature/a", &["a"]);
    f.merge("feature/a", "pool");
    f.release();
    f.git(&["init", "-q", "--bare", &remote]);
    f.git(&["remote", "add", "origin", &remote]);
    f.git(&["push", "-q", "origin", "pool"]);
    let repo = f.open();
    let plan = repo.pool_plan("refs/remotes/origin/pool".into(), "refs/tags/v1".into(), stop()).unwrap();
    let (_, path) = f.build(&plan);
    let new = head(&path);
    repo.replace_pool(plan.clone(), new.clone(), "backup/pool".into()).unwrap();
    assert!(repo.has_new_pool(plan.clone(), new.clone()).unwrap());
    repo.undo().unwrap();
    assert!(!repo.has_new_pool(plan.clone(), new.clone()).unwrap());
    assert_eq!(code(repo.push_pool(plan.clone(), new, None, stop()).unwrap_err()), "pool_undone");
    assert_eq!(git_out(remote.as_ref(), &["rev-parse", "pool"]).trim(), plan.pool_id);
}

#[test]
fn stopping_leaves_no_worktree() {
    let f = Fixture::new("stop");
    f.branch("feature/a", &["a"]);
    f.merge("feature/a", "pool");
    f.release();
    let (repo, plan, stopped) = (f.open(), f.plan(), stop());
    stopped.stop();
    assert_eq!(code(repo.start_pool(plan.clone(), stopped.clone()).unwrap_err()), "stopped");
    assert_eq!(repo.worktrees().unwrap().len(), 1);
    let path = repo.start_pool(plan.clone(), stop()).unwrap();
    let there = RepoHandle::open(path.clone()).unwrap();
    let before = head(&path);
    assert_eq!(code(there.add_to_pool(plan.items[0].clone(), false, "pool".into(), stopped).unwrap_err()), "stopped");
    assert_eq!(head(&path), before);
    // This Otto runs, so its build is no leftover.
    repo.sweep_pools();
    assert!(PathBuf::from(&path).exists());
    // Only what start_pool made can be thrown away.
    let own = f.dir.canonicalize().unwrap().display().to_string();
    assert!(repo.end_pool(own).is_err());
    repo.end_pool(path.clone()).unwrap();
    assert!(!PathBuf::from(&path).parent().unwrap().exists(), "the empty folder goes too");

    // One whose Otto is gone.
    let path = repo.start_pool(plan, stop()).unwrap();
    let mut gone = Command::new("true").spawn().unwrap();
    gone.wait().unwrap();
    let own = git_out(path.as_ref(), &["rev-parse", "--absolute-git-dir"]);
    fs::write(PathBuf::from(own.trim()).join("otto-pool"), gone.id().to_string()).unwrap();
    f.open().sweep_pools();
    assert!(!PathBuf::from(&path).exists());
    assert_eq!(repo.worktrees().unwrap().len(), 1);
}

#[cfg(unix)]
#[test]
fn an_agent_advises_from_names_and_messages_only() {
    let f = Fixture::new("advice");
    f.branch("feature/open", &["a"]);
    f.merge("feature/open", "pool");
    f.git(&["switch", "-q", "pool"]);
    f.commit("env", "TOP-SECRET\n", "point at the test server");
    f.git(&["switch", "-q", "main"]);
    f.release();
    let (repo, plan) = (f.open(), f.plan());
    let seen = f.dir.join(".git/seen");
    let agent = common::fake_agent("pool", &format!(r#"cat > {}; echo '{{"items":[{{"item":0,"carry_over":true,"why":"A setting testers need."}},{{"item":9,"carry_over":true,"why":"?"}}]}}'"#, seen.display()));
    let advice = repo.advise_pool(plan.clone(), agent.clone(), stop()).unwrap();
    assert_eq!(advice.len(), 1, "an item that isn't there is ignored");
    assert_eq!((&advice[0].id, advice[0].carry_over, advice[0].why.as_str()), (&item(&plan, "point at the test server").id, true, "A setting testers need."));
    let prompt = fs::read_to_string(&seen).unwrap();
    assert!(prompt.contains("point at the test server") && prompt.contains("feature/open") && prompt.contains("since 2026-"), "{prompt}");
    assert!(!prompt.contains("TOP-SECRET") && !prompt.contains("t@t"), "{prompt}");

    f.git(&["config", "otto.ai", "false"]);
    assert_eq!(code(repo.advise_pool(plan, agent, stop()).unwrap_err()), "ai_off");
}
