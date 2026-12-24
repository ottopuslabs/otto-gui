//! The history is complete: for any repository and everything it can show, it holds exactly the commits
//! git has, each joined to exactly its parents.

mod common;

use std::{
    collections::{BTreeMap, BTreeSet, HashMap},
    fs,
    io::Write,
    path::Path,
    process::{Command, Stdio},
};

use common::*;
use otto_core::{EdgeKind, LogRow, LogScope, RepoHandle};

fn open(dir: &Path) -> std::sync::Arc<RepoHandle> {
    RepoHandle::open(dir.display().to_string()).unwrap()
}

fn on(name: &str) -> LogScope {
    LogScope::Ref { name: name.into() }
}

/// The parents each commit's lines lead to, followed from row to row as they are drawn.
fn joined(rows: &[LogRow]) -> BTreeMap<&str, BTreeSet<&str>> {
    let mut parents = BTreeMap::new();
    let mut open: HashMap<u32, Vec<&str>> = HashMap::new(); // lane → the commits whose line is on it
    for row in rows {
        parents.insert(row.id.as_str(), BTreeSet::new());
        let mut below: HashMap<u32, Vec<&str>> = HashMap::new();
        for e in row.top.iter().filter(|e| e.kind != EdgeKind::Uncommitted) {
            let children = open.remove(&e.from).unwrap_or_else(|| panic!("a line into {} from nowhere", row.summary));
            if e.to == row.col {
                children.into_iter().for_each(|c| assert!(parents.get_mut(c).unwrap().insert(row.id.as_str())));
            } else {
                assert!(row.bottom.iter().any(|b| (b.from, b.to) == (e.to, e.to)), "a line ends beside {}", row.summary);
                below.entry(e.to).or_default().extend(children);
            }
        }
        assert!(open.is_empty(), "lines that stop above {}", row.summary);
        for e in row.bottom.iter().filter(|e| e.from == row.col && e.kind != EdgeKind::Uncommitted) {
            below.entry(e.to).or_default().push(&row.id);
        }
        open = below;
    }
    assert!(open.is_empty(), "lines past the last commit");
    parents
}

fn same_as_git(repo: &RepoHandle, dir: &Path, scope: LogScope, revs: &[&str]) {
    let rows = repo.log(0, 100_000, scope.clone()).unwrap();
    let git = git_out(dir, &[&["rev-list", "--parents"], revs].concat());
    let git: BTreeMap<&str, BTreeSet<&str>> = git.lines().map(|l| (&l[..40], l.split(' ').skip(1).collect())).collect();
    assert_eq!(rows.len(), git.len(), "{scope:?}");
    assert_eq!(joined(&rows), git, "{scope:?}");
    let mut paged = Vec::new();
    while let page = repo.log(paged.len() as u32, 97, scope.clone()).unwrap()
        && !page.is_empty()
    {
        paged.extend(page);
    }
    assert!(paged == rows, "pages of {scope:?}");
    let last = rows.last().unwrap();
    assert_eq!(repo.log_position(last.id.clone(), scope).unwrap(), Some(rows.len() as u32 - 1));
}

#[test]
fn any_history_is_the_one_git_has() {
    for seed in 1..=3u64 {
        let dir = fresh_repo(&format!("complete-{seed}"));
        // A small generator of its own: the same histories on every run.
        let mut state = seed.wrapping_mul(0x9E37_79B9_7F4A_7C15);
        let mut random = |n: usize| {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            (state % n as u64) as usize
        };
        let mut s = String::new();
        for m in 1..=600usize {
            let branch = random(12);
            let time = 1_000_000_000 + m * 60 - random(5000); // clocks differ
            s += &format!("commit refs/heads/b{branch}\nmark :{m}\ncommitter t <t@t> {time} +0000\ndata 4\n{m:04}\n");
            if m == 1 {
                continue;
            }
            let back = |n: usize| m - 1 - n.min(m - 2);
            let first = back(random(30));
            s += &format!("from :{first}\n");
            let mut merged = vec![first];
            for _ in 0..[0, 0, 0, 1, 1, 3][random(6)] {
                let p = back(random(60));
                if !merged.contains(&p) {
                    s += &format!("merge :{p}\n");
                    merged.push(p);
                }
            }
            if random(20) == 0 {
                s += &format!("reset refs/{}/x{m}\nfrom :{m}\n\n", ["tags", "remotes/origin"][random(2)]);
            }
        }
        // Branches here jump around, which fast-import only does when told to.
        let mut child =
            Command::new("git").args(["fast-import", "--quiet", "--force"]).current_dir(&dir).stdin(Stdio::piped()).spawn().unwrap();
        child.stdin.take().unwrap().write_all(s.as_bytes()).unwrap();
        assert!(child.wait().unwrap().success());
        let names = git_out(&dir, &["for-each-ref", "--format=%(refname)"]);
        git(&dir, &["symbolic-ref", "HEAD", names.lines().next().unwrap()]);

        let repo = open(&dir);
        same_as_git(&repo, &dir, LogScope::All, &["HEAD", "--all"]);
        same_as_git(&repo, &dir, LogScope::Local, &["HEAD", "--branches", "--tags"]);
        same_as_git(&repo, &dir, LogScope::Current, &["HEAD"]);
        for name in names.lines() {
            same_as_git(&repo, &dir, on(name), &[name]);
        }
        fs::remove_dir_all(&dir).unwrap();
    }
}

#[test]
fn a_ref_has_its_own_history_without_a_checkout() {
    let dir = fresh_repo("complete-ref");
    commit_file(&dir, "a", "1", "base");
    git(&dir, &["switch", "-q", "-c", "side"]);
    commit_file(&dir, "b", "1", "on side");
    git(&dir, &["update-ref", "refs/remotes/origin/side", "side"]);
    git(&dir, &["switch", "-q", "main"]);
    commit_file(&dir, "c", "1", "on main");
    git(&dir, &["tag", "-a", "-m", "same name", "side", "main~1"]);
    let repo = open(&dir);
    assert_eq!(repo.tags().unwrap()[0].name, "side", "not tags/side, git's short name beside a branch called the same");
    let log = |name: &str| repo.log(0, 10, on(name)).unwrap().into_iter().map(|r| r.summary).collect::<Vec<_>>();
    assert_eq!(log("refs/heads/side"), ["on side", "base"]);
    assert_eq!(log("refs/remotes/origin/side"), ["on side", "base"]);
    assert_eq!(log("refs/tags/side"), ["base"]);
    assert_eq!(log("refs/heads/main"), ["on main", "base"]);
    // HEAD isn't in it: no line from the working tree.
    let rows = repo.log(0, 10, on("refs/heads/side")).unwrap();
    assert!(rows.iter().all(|r| !r.is_head && r.top.iter().all(|e| e.kind == EdgeKind::Parent)));
    assert_eq!(repo.log_position(rows[0].id.clone(), LogScope::Current).unwrap(), None);
    // A search stays in it.
    let find = |q: &str, name: &str| repo.search_commits(q.into(), on(name), 10).unwrap().len();
    assert_eq!((find("on", "refs/heads/side"), find("on main", "refs/heads/side"), find("on main", "refs/heads/main")), (1, 0, 1));
    // It follows the ref, and is empty without it.
    git(&dir, &["branch", "-q", "-f", "side", "main"]);
    assert_eq!(log("refs/heads/side"), ["on main", "base"]);
    git(&dir, &["branch", "-q", "-D", "side"]);
    assert!(log("refs/heads/side").is_empty() && find("on", "refs/heads/side") == 0);
    assert_eq!(git_out(&dir, &["status", "--porcelain"]), "");
    fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn a_commit_git_would_not_write_does_not_hide_the_rest() {
    let dir = fresh_repo("complete-odd");
    commit_file(&dir, "a", "1", "base");
    let tree = git_out(&dir, &["rev-parse", "HEAD^{tree}"]);
    let add = |headers: &str, message: &[u8]| {
        let parent = git_out(&dir, &["rev-parse", "HEAD"]);
        let mut data = format!("tree {tree}parent {parent}{headers}\n\n").into_bytes();
        data.extend(message);
        let mut child = Command::new("git")
            .args(["hash-object", "-t", "commit", "-w", "--stdin", "--literally"])
            .current_dir(&dir)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        child.stdin.take().unwrap().write_all(&data).unwrap();
        let id = String::from_utf8(child.wait_with_output().unwrap().stdout).unwrap();
        git(&dir, &["update-ref", "HEAD", id.trim()]);
        id.trim().to_string()
    };
    let odd = add("author nobody at all\ncommitter t <t@t> 12 +0000", b"no email");
    add("author A <a@a> tomorrow\ncommitter t <t@t> 12 +0000", b"no date");
    add("author A <a@a> 1 +0000\ncommitter t <t@t> 12 +0000\nencoding ISO-8859-9", b"\xDEi\xFElik");
    commit_file(&dir, "a", "2", "after");
    let repo = open(&dir);
    let rows = repo.log(0, 10, LogScope::All).unwrap();
    assert_eq!(rows.iter().map(|r| r.summary.as_str()).collect::<Vec<_>>(), ["after", "Şişlik", "no date", "no email", "base"]);
    assert_eq!((rows[3].author.as_str(), rows[3].time), ("nobody at all", 0));
    assert_eq!(repo.commit_detail(odd).unwrap().author, "nobody at all");
    let find = |q: &str| repo.search_commits(q.into(), LogScope::Current, 10).unwrap().into_iter().map(|r| r.summary).collect::<Vec<_>>();
    assert_eq!(find("base"), ["base"], "searches past them");
    assert_eq!(find("şişlik"), ["Şişlik"]);
    assert_eq!(find("nobody"), ["no email"]);
    fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn refs_that_look_like_others_are_told_apart() {
    let dir = fresh_repo("complete-refs");
    commit_file(&dir, "a", "1", "base");
    let base = git_out(&dir, &["rev-parse", "HEAD"]);
    git(&dir, &["switch", "-q", "-c", "fix/HEAD"]);
    commit_file(&dir, "a", "2", "on a branch called fix/HEAD");
    git(&dir, &["switch", "-q", "main"]);

    // An agent at work in a worktree without a branch.
    let other = std::env::temp_dir().join(format!("otto-complete-other-{}", std::process::id()));
    let _ = fs::remove_dir_all(&other);
    let repo = open(&dir);
    let before = repo.refs_version().unwrap();
    git(&dir, &["worktree", "add", "-q", "--detach", &other.display().to_string()]);
    commit_file(&other, "a", "3", "no branch");
    assert_ne!(repo.refs_version().unwrap(), before, "seen without a ref moving");
    let log = |repo: &RepoHandle, scope| repo.log(0, 10, scope).unwrap().into_iter().map(|r| r.summary).collect::<BTreeSet<_>>();
    let all = BTreeSet::from(["base", "on a branch called fix/HEAD", "no branch"].map(String::from));
    assert_eq!(log(&repo, LogScope::All), all);
    assert_eq!(log(&repo, LogScope::Local), all);
    assert_eq!(log(&repo, LogScope::Current).len(), 1);
    same_as_git(&repo, &dir, LogScope::All, &["HEAD", "--all"]);
    // Its history alone, by its commit; gone once it moves on.
    let at = git_out(&other, &["rev-parse", "HEAD"]);
    same_as_git(&open(&dir), &dir, on(at.trim()), &[at.trim()]);
    assert!(open(&dir).log(0, 10, on(&"0".repeat(40))).unwrap().is_empty());

    // Seen from there, the main worktree's detached HEAD counts the same way.
    git(&dir, &["switch", "-q", "--detach"]);
    commit_file(&dir, "a", "4", "main worktree, no branch");
    assert!(log(&open(&other), LogScope::All).contains("main worktree, no branch"));

    // A stand-in for a commit isn't one more ref on it.
    git(&dir, &["replace", base.trim(), "fix/HEAD"]);
    assert!(open(&dir).log(0, 10, LogScope::All).unwrap().iter().flat_map(|r| &r.refs).all(|n| !n.contains(base.trim())));
    fs::remove_dir_all(&other).unwrap();
    fs::remove_dir_all(&dir).unwrap();
}
