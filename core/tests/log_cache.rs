//! log() keeps its walk between calls. Whatever happens to the repository in between, the answer must
//! be the one a handle opened just now gives, and the order the one git gives.

mod common;

use std::{
    collections::HashMap,
    fs,
    io::Write,
    path::Path,
    process::{Command, Stdio},
};

use common::*;
use otto_core::{LogRow, LogScope, RepoHandle};

const SCOPES: [LogScope; 3] = [LogScope::All, LogScope::Local, LogScope::Current];

fn open(dir: &Path) -> std::sync::Arc<RepoHandle> {
    RepoHandle::open(dir.display().to_string()).unwrap()
}

/// `n` commits a minute apart: a line with a side branch of one commit merged into every third, a tag
/// every 100. `git commit` would give them all the same second, and the order of branches depends on it.
fn history(dir: &Path, n: usize) {
    let mut child = Command::new("git").args(["fast-import", "--quiet"]).current_dir(dir).stdin(Stdio::piped()).spawn().unwrap();
    let mut out = child.stdin.take().unwrap();
    for m in 1..=n {
        let time = 1_000_000_000 + m * 60;
        writeln!(out, "commit refs/heads/main\nmark :{m}\ncommitter t <t@t> {time} +0000\ndata 8\nc{m:07}").unwrap();
        match m % 3 {
            1 if m > 1 => writeln!(out, "from :{}", m - 1),
            2 => writeln!(out, "from :{}", m - 1),
            0 => writeln!(out, "from :{}\nmerge :{}", m - 2, m - 1),
            _ => Ok(()),
        }
        .unwrap();
        if m % 100 == 0 {
            writeln!(out, "reset refs/tags/t{m}\nfrom :{m}\n").unwrap();
        }
    }
    drop(out);
    assert!(child.wait().unwrap().success());
    git(dir, &["reset", "-q", "--hard"]);
}

/// `repo`, which has answered before, against a new handle and against git: whole and in pages.
fn same_as_fresh(repo: &RepoHandle, dir: &Path, after: &str) {
    for scope in SCOPES {
        let fresh = open(dir).log(0, 10_000, scope.clone()).unwrap();
        assert_eq!(repo.log(0, 10_000, scope.clone()).unwrap(), fresh, "{scope:?} after {after}");
        let mut paged: Vec<LogRow> = Vec::new();
        for limit in [1, 2, 700, 10_000] {
            paged.extend(repo.log(paged.len() as u32, limit, scope.clone()).unwrap());
        }
        assert_eq!(paged, fresh, "pages of {scope:?} after {after}");
        assert!(repo.log(fresh.len() as u32 + 600, 5, scope.clone()).unwrap().is_empty());

        let hidden = ["--exclude=refs/stash", "--exclude=refs/otto/*", "--exclude=refs/remotes/*/HEAD"];
        let refs: &[&str] = match scope {
            LogScope::All => &["HEAD", "--all"],
            LogScope::Local => &["HEAD", "--branches", "--tags"],
            _ => &["HEAD"],
        };
        let ids: String = fresh.iter().map(|r| format!("{}\n", r.id)).collect();
        let want = git_out(dir, &[&["rev-list", "--topo-order"], &hidden[..], refs].concat());
        let head = git_out(dir, &["rev-parse", "HEAD"]);
        let graph = git_out(dir, &[&["rev-list", "--parents"], &hidden[..], refs].concat());
        let has_children = graph.lines().any(|l| l.split(' ').skip(1).any(|p| p == head.trim()));
        if has_children || want.starts_with(&head) {
            assert_eq!(ids, want, "{scope:?} against git after {after}");
        } else {
            // A newer branch than HEAD's: git puts it first, Otto puts HEAD first. The rest is git's rule.
            assert_eq!(fresh[0].id, head.trim(), "{scope:?}: HEAD first after {after}");
            let (mut ours, mut theirs): (Vec<&str>, Vec<&str>) = (ids.lines().collect(), want.lines().collect());
            ours.sort_unstable();
            theirs.sort_unstable();
            assert_eq!(ours, theirs, "{scope:?}: the same commits as git after {after}");
            let row: HashMap<&str, usize> = fresh.iter().enumerate().map(|(n, r)| (r.id.as_str(), n)).collect();
            for l in graph.lines() {
                let mut l = l.split(' ');
                let child = row[l.next().unwrap()];
                assert!(l.all(|p| row[p] > child), "{scope:?}: a parent above its child after {after}");
            }
        }
    }
}

#[test]
fn head_comes_before_a_newer_branch() {
    let dir = fresh_repo("log-head-first");
    history(&dir, 10);
    git(&dir, &["branch", "newer", "main~1"]); // so main has no child
    git(&dir, &["checkout", "-q", "newer"]);
    let time = |m: u32| [("GIT_COMMITTER_DATE", format!("{} +0000", 1_000_000_000 + m * 60))];
    assert!(Command::new("git").args(["commit", "-q", "--allow-empty", "-m", "newer"]).current_dir(&dir).envs(time(20)).status().unwrap().success());
    git(&dir, &["checkout", "-q", "main"]);
    let repo = open(&dir);
    let log = repo.log(0, 3, LogScope::All).unwrap();
    assert_eq!((log[0].is_head, log[0].col), (true, 0), "main first, in the first lane");
    assert_eq!(log.iter().position(|r| r.summary == "newer"), Some(1), "then the newer branch");
    same_as_fresh(&repo, &dir, "a newer branch");
    fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn a_kept_walk_answers_like_a_new_one() {
    let dir = fresh_repo("log-cache");
    history(&dir, 1100);
    let repo = open(&dir);
    same_as_fresh(&repo, &dir, "opening");
    let mut time = 1_700_000_000;
    let mut step = |args: &[&str]| {
        time += 60; // as in history()
        let date = format!("{time} +0000");
        assert!(Command::new("git").args(args).current_dir(&dir).env("GIT_COMMITTER_DATE", date).status().unwrap().success(), "{args:?}");
        same_as_fresh(&repo, &dir, &args.join(" "));
    };

    fs::write(dir.join("a.txt"), "a").unwrap();
    step(&["add", "a.txt"]); // nothing moved
    step(&["commit", "-q", "-m", "one"]);
    step(&["commit", "-q", "--amend", "-m", "one, better"]);
    step(&["branch", "here"]); // only a name on a row
    step(&["branch", "old", "t300"]);
    step(&["checkout", "-q", "here"]); // same commit
    step(&["checkout", "-q", "old"]); // HEAD moves to another row
    step(&["commit", "-q", "--allow-empty", "-m", "on old"]);
    step(&["tag", "-a", "-m", "annotated", "v1"]);
    step(&["update-ref", "refs/remotes/origin/main", "t1000"]);
    step(&["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main"]);
    step(&["checkout", "-q", "main"]);
    step(&["branch", "-q", "-D", "old"]); // v1 still has its commit
    step(&["tag", "-d", "v1"]); // now nothing has
    step(&["update-ref", "-d", "refs/remotes/origin/main"]);
    fs::write(dir.join("a.txt"), "changed").unwrap();
    step(&["stash", "push", "-q"]);
    step(&["stash", "pop", "-q"]);
    step(&["pack-refs", "--all"]);
    step(&["commit-graph", "write", "--reachable"]); // the same commits, read from another file
    step(&["commit", "-q", "-a", "-m", "not in the commit-graph"]);
    step(&["checkout", "-q", "--detach", "t700"]);
    fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn pages_in_any_order_and_from_many_threads() {
    let dir = fresh_repo("log-threads");
    history(&dir, 1100);
    let all = SCOPES.map(|scope| open(&dir).log(0, 10_000, scope).unwrap());
    let repo = open(&dir);
    std::thread::scope(|s| {
        for t in 0..8 {
            let (repo, all) = (&repo, &all);
            s.spawn(move || {
                for skip in [1080, 499, 0, 1000, 500, 501, 999] {
                    let scope = (t + skip) % 3;
                    let want = &all[scope][skip..(skip + 60).min(all[scope].len())];
                    assert_eq!(repo.log(skip as u32, 60, SCOPES[scope].clone()).unwrap(), want, "{skip}");
                }
            });
        }
    });
    fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn refs_version_changes_with_refs_and_head_only() {
    let dir = fresh_repo("refs-version");
    commit_file(&dir, "a.txt", "a", "init");
    let repo = open(&dir);
    let mut last = repo.refs_version().unwrap();
    let mut changed = |args: &[&str]| {
        git(&dir, args);
        let now = repo.refs_version().unwrap();
        now != std::mem::replace(&mut last, now)
    };
    fs::write(dir.join("a.txt"), "b").unwrap();
    assert!(!changed(&["add", "a.txt"]));
    assert!(changed(&["commit", "-q", "-m", "b"]));
    assert!(changed(&["branch", "x"]));
    assert!(changed(&["switch", "-q", "x"]), "HEAD names another branch on the same commit");
    assert!(changed(&["checkout", "-q", "--detach"]));
    assert!(changed(&["tag", "v1"]));
    assert!(changed(&["update-ref", "refs/otto/checkpoints/1", "HEAD"]), "checkpoints are read with the refs");
    assert!(!changed(&["pack-refs", "--all"]));
    assert!(changed(&["tag", "-d", "v1"]));
    fs::remove_dir_all(&dir).unwrap();
}

/// `git clone --depth` leaves out the commits below a boundary that still names them as parents.
#[test]
fn a_shallow_clone_shows_what_it_has_and_the_rest_once_fetched() {
    let origin = fresh_repo("shallow-origin");
    for i in 0..5 {
        commit_file(&origin, "f", &format!("{i}\n"), &format!("c{i}"));
    }
    let tmp = fresh_repo("shallow");
    fs::remove_dir_all(&tmp).unwrap();
    git(&origin, &["clone", "-q", "--depth", "2", &format!("file://{}", origin.display()), tmp.to_str().unwrap()]);
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let log = || repo.log(0, 100, LogScope::All).unwrap().into_iter().map(|r| r.summary).collect::<Vec<_>>();
    assert_eq!(log(), ["c4", "c3"]);
    let boundary = repo.log(1, 1, LogScope::All).unwrap().remove(0);
    assert!(boundary.bottom.is_empty(), "no lane into nowhere");
    assert_eq!(repo.commit_files(boundary.id).unwrap().len(), 1);
    let found = |q: &str| repo.search_commits(q.into(), LogScope::All, 100).unwrap().into_iter().map(|r| r.summary).collect::<Vec<_>>();
    assert_eq!(found("c"), ["c4", "c3"], "search stops at the boundary too");

    git(&tmp, &["fetch", "-q", "--unshallow"]);
    assert_eq!(log(), ["c4", "c3", "c2", "c1", "c0"]);
    assert_eq!(found("c"), log(), "and finds what was fetched");
}
