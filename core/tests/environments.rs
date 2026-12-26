//! Which branch is in which environment: every way a branch gets somewhere, and out again.

mod common;

use std::{
    fs,
    path::{Path, PathBuf},
    process::Command,
    sync::Arc,
};

use common::{fresh_repo, git_out};
use otto_core::{BranchPlaces, AppEnvironment, EnvironmentCell, EnvironmentSource, EnvironmentPick, PlacedBranch, Presence, PresenceReason, RepoHandle, StopSignal};

/// A repository whose clock moves an hour with each command, so that every commit has its own time.
struct Fixture {
    dir: PathBuf,
    hour: std::cell::Cell<i64>,
}

const START: i64 = 1_780_000_000;

impl Fixture {
    /// `main` with one commit, and `pool` at it.
    fn new(name: &str) -> Self {
        let f = Self { dir: fresh_repo(&format!("env-{name}")), hour: Default::default() };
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

    fn time(&self, rev: &str) -> i64 {
        git_out(&self.dir, &["show", "-s", "--format=%ct", &format!("{rev}^{{commit}}")]).trim().parse().unwrap()
    }

    fn places(&self, views: Vec<EnvironmentPick>, compare: bool) -> BranchPlaces {
        let repo = RepoHandle::open(self.dir.display().to_string()).unwrap();
        repo.branch_places(views, 100, compare.then(|| Arc::new(StopSignal::new()))).unwrap()
    }

    /// The cell of `branch` in `pool`, quickly and with the changes compared.
    fn in_pool(&self, branch: &str) -> [EnvironmentCell; 2] {
        [false, true].map(|compare| row(&self.places(vec![view("refs/heads/pool")], compare), branch).cells[0].clone())
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.dir);
    }
}

/// An environment from a full branch name or a tag pattern.
fn view(source: &str) -> EnvironmentPick {
    let source = if source.starts_with("refs/") { EnvironmentSource::Branch { name: source.into() } } else { EnvironmentSource::Tags { pattern: source.into() } };
    EnvironmentPick { environment: AppEnvironment { app: String::new(), name: "e".into(), source }, release: None }
}

fn row<'a>(places: &'a BranchPlaces, name: &str) -> &'a PlacedBranch {
    places.branches.iter().find(|b| b.name == name).unwrap_or_else(|| panic!("no {name} among {:?}", names(places)))
}

fn names(places: &BranchPlaces) -> Vec<&str> {
    places.branches.iter().map(|b| b.name.as_str()).collect()
}

#[test]
fn merged_or_not() {
    let f = Fixture::new("merged");
    f.branch("feature/in", &["a", "b"]);
    f.branch("feature/out", &["c"]);
    f.merge("feature/in", "pool");
    for cell in f.in_pool("feature/in") {
        assert_eq!((cell.presence, cell.missing, cell.reason), (Presence::In, 0, None));
        assert_eq!((cell.commit, cell.time, cell.by.as_deref()), (Some(f.id("pool")), Some(f.time("pool")), Some("t")));
    }
    let [quick, compared] = f.in_pool("feature/out");
    assert_eq!((quick.presence, quick.missing, quick.commit, quick.compared), (Presence::Out, 1, None, false));
    assert_eq!((compared.presence, compared.compared), (Presence::Out, true));
    // The lines work goes through aren't work, newest first.
    assert_eq!(names(&f.places(vec![view("refs/heads/pool")], false)), ["feature/out", "feature/in"]);
}

#[test]
fn went_on_after_its_merge() {
    let f = Fixture::new("went-on");
    f.branch("feature/x", &["a"]);
    f.merge("feature/x", "pool");
    let first = f.id("pool");
    f.git(&["switch", "-q", "feature/x"]);
    f.commit("b", "b\n", "b");
    // What main brings in isn't the branch's.
    f.git(&["switch", "-q", "main"]);
    f.commit("m", "m\n", "on main");
    f.merge("main", "feature/x");
    f.git(&["switch", "-q", "feature/x"]);
    f.commit("c", "c\n", "c");
    f.git(&["switch", "-q", "main"]);
    for cell in f.in_pool("feature/x") {
        assert_eq!((cell.presence, cell.missing, cell.commit), (Presence::Partly, 2, Some(first.clone())));
    }
    // Merged a second time: there since then.
    f.merge("feature/x", "pool");
    for cell in f.in_pool("feature/x") {
        assert_eq!((cell.presence, cell.missing, cell.commit), (Presence::In, 0, Some(f.id("pool"))));
    }
}

#[test]
fn only_main_was_merged_into_it_since() {
    let f = Fixture::new("main-only");
    f.branch("feature/x", &["a"]);
    f.merge("feature/x", "pool");
    f.commit("m", "m\n", "on main");
    f.merge("main", "feature/x");
    for cell in f.in_pool("feature/x") {
        assert_eq!((cell.presence, cell.missing), (Presence::In, 0));
    }
}

#[test]
fn fast_forwarded() {
    let f = Fixture::new("ff");
    f.branch("feature/x", &["a"]);
    f.git(&["switch", "-q", "pool"]);
    f.git(&["merge", "-q", "--ff-only", "feature/x"]);
    f.git(&["switch", "-q", "main"]);
    for cell in f.in_pool("feature/x") {
        assert_eq!((cell.presence, cell.commit, cell.time), (Presence::In, None, None));
    }
}

#[test]
fn squashed_rebased_and_picked() {
    let f = Fixture::new("copies");
    f.branch("feature/squashed", &["a", "b"]);
    f.branch("feature/rebased", &["c", "d"]);
    f.branch("feature/picked", &["e"]);
    f.branch("feature/half", &["g", "h"]);
    f.git(&["switch", "-q", "pool"]);
    f.commit("other", "o\n", "something else");
    f.git(&["merge", "-q", "--squash", "feature/squashed"]);
    f.git(&["commit", "-q", "-m", "Squashed (#1)"]);
    let squash = f.id("HEAD");
    f.git(&["cherry-pick", "feature/rebased~1", "feature/rebased"]);
    let rebased = f.id("HEAD");
    f.git(&["cherry-pick", "-x", "feature/picked"]);
    f.git(&["cherry-pick", "feature/half~1"]);
    f.git(&["switch", "-q", "main"]);

    let [quick, compared] = f.in_pool("feature/squashed");
    assert_eq!((quick.presence, quick.compared), (Presence::Out, false));
    assert_eq!((compared.presence, compared.reason, compared.commit), (Presence::Probably, Some(PresenceReason::SameChanges), Some(squash)));
    let [_, compared] = f.in_pool("feature/rebased");
    assert_eq!((compared.presence, compared.missing, compared.commit), (Presence::Probably, 0, Some(rebased)));
    for cell in f.in_pool("feature/picked") {
        assert_eq!((cell.presence, cell.reason.is_some()), (Presence::Probably, true));
    }
    let [_, half] = f.in_pool("feature/half");
    assert_eq!((half.presence, half.missing, half.reason), (Presence::Partly, 1, Some(PresenceReason::SameChanges)));
}

#[test]
fn rebased_after_its_merge() {
    let f = Fixture::new("rewritten");
    f.branch("feature/x", &["a"]);
    f.merge("feature/x", "pool");
    f.commit("m", "m\n", "on main");
    f.git(&["switch", "-q", "feature/x"]);
    f.git(&["rebase", "-q", "main"]);
    f.commit("b", "b\n", "b");
    f.git(&["switch", "-q", "main"]);
    let [quick, compared] = f.in_pool("feature/x");
    assert_eq!((quick.presence, quick.reason, quick.commit), (Presence::Partly, Some(PresenceReason::Rewritten), Some(f.id("pool"))));
    assert_eq!((compared.presence, compared.missing, compared.reason), (Presence::Partly, 1, Some(PresenceReason::SameChanges)));
}

#[test]
fn deleted() {
    let f = Fixture::new("deleted");
    f.branch("feature/gone", &["a"]);
    f.branch("feature/gone-too", &["b"]);
    f.merge("feature/gone", "pool");
    f.merge("feature/gone-too", "pool");
    f.git(&["branch", "-q", "-D", "feature/gone", "feature/gone-too"]);
    let views = || vec![view("refs/heads/pool"), view("refs/heads/main")];
    let places = f.places(views(), true);
    let gone = row(&places, "feature/gone");
    assert_eq!((gone.full_name.clone(), gone.id.clone()), (None, f.id("pool~1^2")));
    assert_eq!((gone.cells[0].presence, gone.cells[0].commit.clone(), gone.cells[1].presence), (Presence::In, Some(f.id("pool~1")), Presence::Out));
    let repo = RepoHandle::open(f.dir.display().to_string()).unwrap();
    let few = repo.branch_places(views(), 1, None).unwrap();
    assert_eq!((names(&few), few.more_deleted), (vec!["feature/gone-too"], 1));
}

#[test]
fn reverted_and_brought_back() {
    let f = Fixture::new("reverted");
    f.branch("feature/x", &["a", "b"]);
    f.merge("feature/x", "pool");
    let merge = f.id("pool");
    f.git(&["switch", "-q", "pool"]);
    f.git(&["revert", "--no-edit", "-m", "1", "HEAD"]);
    let revert = f.id("HEAD");
    f.git(&["switch", "-q", "main"]);
    for cell in f.in_pool("feature/x") {
        assert_eq!((cell.presence, cell.commit, cell.reverted_by, cell.reverted_at), (Presence::Reverted, Some(merge.clone()), Some(revert.clone()), Some(f.time(&revert))));
    }
    // Merging it again with a new commit doesn't bring the old ones back.
    f.git(&["switch", "-q", "feature/x"]);
    f.commit("c", "c\n", "c");
    f.merge("feature/x", "pool");
    assert_eq!(f.in_pool("feature/x").map(|c| c.presence), [Presence::Reverted; 2]);
    // Reverting the revert does.
    f.git(&["switch", "-q", "pool"]);
    f.git(&["revert", "--no-edit", &revert]);
    f.git(&["switch", "-q", "main"]);
    assert_eq!(f.in_pool("feature/x").map(|c| c.presence), [Presence::In; 2]);
}

#[test]
fn reverted_in_another_environment_only() {
    let f = Fixture::new("reverted-elsewhere");
    f.branch("feature/x", &["a"]);
    f.merge("feature/x", "main");
    f.merge("main", "pool");
    f.git(&["revert", "--no-edit", "-m", "1", "HEAD"]);
    let places = f.places(vec![view("refs/heads/pool"), view("refs/heads/main")], true);
    assert_eq!(row(&places, "feature/x").cells.iter().map(|c| c.presence).collect::<Vec<_>>(), [Presence::In, Presence::Reverted]);
}

#[test]
fn two_apps_and_their_releases() {
    let f = Fixture::new("apps");
    f.branch("feature/one", &["a"]);
    f.branch("feature/two", &["b"]);
    f.branch("feature/three", &["c"]);
    f.git(&["tag", "web/v1.9.0"]);
    // A release branch: what it has isn't one feature's, though it is deleted.
    f.git(&["branch", "release/1.10"]);
    f.merge("feature/one", "release/1.10");
    f.git(&["switch", "-q", "release/1.10"]);
    f.commit("fix", "fix\n", "last fix");
    f.git(&["tag", "web/v1.10.0-rc.1"]);
    f.git(&["switch", "-q", "main"]);
    f.merge("release/1.10", "main");
    f.git(&["tag", "-a", "-m", "", "web/v1.10.0"]);
    f.git(&["branch", "-q", "-D", "release/1.10"]);
    f.merge("feature/two", "main");
    f.git(&["tag", "api/v0.1.0"]);
    f.git(&["tag", "web/v1.11.0"]);
    let repo = RepoHandle::open(f.dir.display().to_string()).unwrap();
    assert_eq!(repo.releases("web/v*".into()).unwrap(), ["web/v1.11.0", "web/v1.10.0", "web/v1.9.0"]);
    let mut views = vec![view("web/v*"), view("api/v*"), view("web/v*-rc*")];
    let places = f.places(views.clone(), true);
    let at: Vec<_> = places.columns.iter().map(|c| c.at.as_deref().unwrap()).collect();
    assert_eq!(at, ["web/v1.11.0", "api/v0.1.0", "web/v1.10.0-rc.1"]);
    assert_eq!(places.columns[0].releases, ["web/v1.11.0", "web/v1.10.0", "web/v1.9.0"]);
    let shown = |places: &BranchPlaces, name: &str| row(places, name).cells.iter().map(|c| (c.presence, c.release.clone())).collect::<Vec<_>>();
    let some = |s: &str| Some(s.to_string());
    assert_eq!(shown(&places, "feature/one"), [(Presence::In, some("web/v1.10.0")), (Presence::In, some("api/v0.1.0")), (Presence::In, some("web/v1.10.0-rc.1"))]);
    assert_eq!(shown(&places, "feature/two"), [(Presence::In, some("web/v1.11.0")), (Presence::In, some("api/v0.1.0")), (Presence::Out, None)]);
    assert_eq!(shown(&places, "feature/three"), [(Presence::Out, None), (Presence::Out, None), (Presence::Out, None)]);
    assert_eq!(names(&places).len(), 3);
    // An older release instead of the newest.
    views[0].release = some("web/v1.10.0");
    let places = f.places(views, false);
    assert_eq!((places.columns[0].at.as_deref(), row(&places, "feature/two").cells[0].presence), (Some("web/v1.10.0"), Presence::Out));
}

#[test]
fn a_branch_from_another_branch() {
    let f = Fixture::new("stacked");
    f.branch("feature/below", &["a"]);
    f.git(&["switch", "-q", "-c", "feature/above", "feature/below"]);
    f.commit("b", "b\n", "b");
    f.merge("feature/below", "pool");
    for cell in f.in_pool("feature/above") {
        assert_eq!((cell.presence, cell.missing), (Presence::Out, 1));
    }
}

#[test]
fn here_and_on_the_remote() {
    let f = Fixture::new("remote");
    f.branch("feature/x", &["a"]);
    let remote = |name: &str, at: &str| f.git(&["update-ref", &format!("refs/remotes/origin/{name}"), at]);
    f.git(&["remote", "add", "origin", "https://example.com/x.git"]);
    remote("feature/x", "feature/x");
    remote("feature/theirs", "feature/x");
    remote("main", "main");
    f.git(&["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main"]);
    // One commit here that isn't pushed: this is the newer one.
    f.git(&["switch", "-q", "feature/x"]);
    f.commit("b", "b\n", "b");
    let places = f.places(vec![view("refs/heads/pool")], false);
    assert_eq!(row(&places, "feature/x").full_name.as_deref(), Some("refs/heads/feature/x"));
    assert_eq!(row(&places, "feature/theirs").full_name.as_deref(), Some("refs/remotes/origin/feature/theirs"));
    assert_eq!(names(&places).len(), 2);
    // Somebody pushed since: theirs is.
    f.git(&["reset", "-q", "--hard", "HEAD~1"]);
    f.commit("c", "c\n", "c");
    remote("feature/x", "feature/x");
    f.git(&["reset", "-q", "--hard", "HEAD~1"]);
    let places = f.places(vec![view("refs/heads/pool")], false);
    assert_eq!(row(&places, "feature/x").full_name.as_deref(), Some("refs/remotes/origin/feature/x"));
}

#[test]
fn kept_in_the_repository() {
    let f = Fixture::new("settings");
    let repo = RepoHandle::open(f.dir.display().to_string()).unwrap();
    assert_eq!(repo.environments().unwrap(), None);
    let mine = vec![AppEnvironment { app: "web".into(), name: "Üretim \"1\"".into(), source: EnvironmentSource::Tags { pattern: "web/v*".into() } }, view("refs/heads/pool").environment];
    repo.set_environments(mine.clone()).unwrap();
    assert_eq!(repo.environments().unwrap(), Some(mine));
    repo.set_environments(vec![]).unwrap();
    assert_eq!(repo.environments().unwrap(), Some(vec![]));
    assert_eq!(repo.suggested_environments().unwrap(), [AppEnvironment { app: String::new(), name: "Test pool".into(), source: EnvironmentSource::Branch { name: "refs/heads/pool".into() } }]);
}

#[test]
fn an_environment_that_is_gone_and_an_empty_repository() {
    let f = Fixture::new("gone");
    f.branch("feature/x", &["a"]);
    let places = f.places(vec![view("refs/heads/nothing"), view("v*")], true);
    assert!(places.columns.iter().all(|c| c.at.is_none() && c.id.is_none()));
    assert!(row(&places, "feature/x").cells.iter().all(|c| c.presence == Presence::Out));
    let empty = fresh_repo("env-empty");
    let repo = RepoHandle::open(empty.display().to_string()).unwrap();
    assert!(repo.branch_places(vec![view("refs/heads/pool")], 10, None).unwrap().branches.is_empty());
    fs::remove_dir_all(Path::new(&empty)).unwrap();
}

#[test]
fn a_ref_that_moves_is_seen_and_a_stop_is_heeded() {
    let f = Fixture::new("moves");
    f.branch("feature/x", &["a"]);
    let repo = RepoHandle::open(f.dir.display().to_string()).unwrap();
    let cell = |compare| repo.branch_places(vec![view("refs/heads/pool")], 10, compare).map(|p| row(&p, "feature/x").cells[0].presence);
    assert_eq!(cell(None).unwrap(), Presence::Out);
    f.merge("feature/x", "pool");
    assert_eq!(cell(None).unwrap(), Presence::In);
    f.branch("feature/y", &["b"]);
    let stop = Arc::new(StopSignal::new());
    stop.stop();
    assert!(cell(Some(stop)).is_err());
    assert_eq!(cell(None).unwrap(), Presence::In);
}
