//! The history's graph: the working tree's lane, how wide parallel branches make it, and folding
//! merged branches.

mod common;

use std::path::Path;

use common::*;
use otto_core::{EdgeKind, LogRow, LogScope, RepoHandle};

fn open(dir: &Path) -> std::sync::Arc<RepoHandle> {
    RepoHandle::open(dir.display().to_string()).unwrap()
}

fn ids(rows: &[LogRow]) -> Vec<String> {
    rows.iter().map(|r| r.id.clone()).collect()
}

/// Lanes a row touches: its node and both ends of every edge.
fn lanes(r: &LogRow) -> u32 {
    r.top.iter().chain(&r.bottom).flat_map(|e| [e.from, e.to]).chain([r.col]).max().unwrap() + 1
}

/// `n` side branches that overlap in time: branch i starts at main's commit x_i and has two commits;
/// after all of them main merges them one by one. Marks: x_i = i, branch i = 100 + i, 200 + i
/// (its tip), merge i = 300 + i. Returns the repository.
fn overlapping(name: &str, n: usize) -> std::path::PathBuf {
    let dir = fresh_repo(name);
    let mut s = String::new();
    let mut time = 1_000_000_000;
    let mut commit = |s: &mut String, branch: &str, mark: usize, from: Option<usize>, merge: Option<usize>| {
        time += 60;
        s.push_str(&format!("commit refs/heads/{branch}\nmark :{mark}\ncommitter t <t@t> {time} +0000\ndata 5\nc{mark:03}\n"));
        if let Some(f) = from {
            s.push_str(&format!("from :{f}\n"));
        }
        if let Some(m) = merge {
            s.push_str(&format!("merge :{m}\n"));
        }
    };
    for i in 1..=n {
        commit(&mut s, "main", i, (i > 1).then(|| i - 1), None);
    }
    for i in 1..=n {
        commit(&mut s, &format!("b{i}"), 100 + i, Some(i), None);
        commit(&mut s, &format!("b{i}"), 200 + i, Some(100 + i), None);
    }
    for i in 1..=n {
        commit(&mut s, "main", 300 + i, Some(if i == 1 { n } else { 299 + i }), Some(200 + i));
    }
    fast_import(&dir, &s);
    for i in 1..=n {
        git(&dir, &["branch", "-q", "-D", &format!("b{i}")]); // merged and gone, as usual
    }
    git(&dir, &["reset", "-q", "--hard"]);
    dir
}

fn id_of(dir: &Path, summary: &str) -> String {
    git_out(dir, &["rev-parse", &format!(":/^{summary}")]).trim().to_string()
}

#[test]
fn uncommitted_lane_reaches_head_below_newer_commits() {
    let dir = fresh_repo("graph-head");
    for i in 0..6 {
        commit_file(&dir, "f.txt", &i.to_string(), &format!("c{i}"));
    }
    git(&dir, &["switch", "-q", "-c", "old", "HEAD~3"]);
    let rows = open(&dir).log(0, 100, LogScope::All).unwrap();
    let head = rows.iter().position(|r| r.is_head).unwrap();
    assert_eq!(head, 3, "three newer commits on main above HEAD");
    let uncommitted = |es: &[otto_core::Edge]| es.iter().filter(|e| e.kind == EdgeKind::Uncommitted).map(|e| (e.from, e.to)).collect::<Vec<_>>();
    for r in &rows[..head] {
        assert_eq!(uncommitted(&r.top), vec![(0, 0)], "the working tree's line passes {}", r.summary);
        assert_eq!(uncommitted(&r.bottom), vec![(0, 0)]);
        assert_ne!(r.col, 0, "lane 0 is HEAD's");
    }
    assert_eq!((rows[head].col, uncommitted(&rows[head].top), uncommitted(&rows[head].bottom)), (0, vec![(0, 0)], vec![]));
    assert!(rows[head + 1..].iter().all(|r| uncommitted(&r.top).is_empty()));

    // Detached HEAD the same; without one (Current) HEAD is the first row.
    git(&dir, &["switch", "-q", "--detach", "HEAD~1"]);
    let rows = open(&dir).log(0, 100, LogScope::All).unwrap();
    let head = rows.iter().position(|r| r.is_head).unwrap();
    assert_eq!((head, rows[head].col, uncommitted(&rows[head].top)), (4, 0, vec![(0, 0)]));
    let rows = open(&dir).log(0, 100, LogScope::Current).unwrap();
    assert!(rows[0].is_head && uncommitted(&rows[0].top) == vec![(0, 0)]);
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn parallel_branches_take_a_lane_each_and_no_more() {
    let n = 15;
    let dir = overlapping("graph-wide", n);
    let rows = open(&dir).log(0, 1000, LogScope::All).unwrap();
    assert_eq!(rows.len(), 4 * n);
    let widest = rows.iter().map(lanes).max().unwrap();
    // Every branch waits for its start at once, beside main's line (and the working tree's, which
    // main's line is on).
    assert!(widest <= n as u32 + 2, "{widest} lanes for {n} branches");
    assert!(widest > n as u32 / 2, "the branches do overlap: {widest}");
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn folding_hides_a_branch_and_unfolding_brings_it_back() {
    let n = 4;
    let dir = overlapping("graph-fold", n);
    let repo = open(&dir);
    let open_rows = repo.log(0, 1000, LogScope::All).unwrap();
    let tip = |i: usize| id_of(&dir, &format!("c{:03}", 200 + i));
    let branch = |i: usize| [id_of(&dir, &format!("c{:03}", 100 + i)), tip(i)];
    for i in 1..=n {
        for id in branch(i) {
            assert_eq!(open_rows.iter().find(|r| r.id == id).unwrap().fold, Some(tip(i)), "c{i} can fold");
        }
    }
    assert!(open_rows.iter().filter(|r| r.fold.is_none()).count() == 2 * n, "main's commits and merges stay");

    // Everything folded: exactly the branches' commits go, the rest keep git's order.
    repo.set_folds(true, vec![]);
    let folded = repo.log(0, 1000, LogScope::All).unwrap();
    let hidden: Vec<String> = (1..=n).flat_map(branch).collect();
    let rest: Vec<String> = ids(&open_rows).into_iter().filter(|id| !hidden.contains(id)).collect();
    assert_eq!(ids(&folded), rest);
    assert_eq!(repo.folded_into(branch(2)[0].clone(), LogScope::All).unwrap(), Some(tip(2)));
    assert_eq!(repo.folded_into(rest[0].clone(), LogScope::All).unwrap(), None);
    // Each merge's line goes to where its branch began, marked as the folded branch.
    for i in 1..=n {
        let line = EdgeKind::Folded { branch: tip(i) };
        let merge = folded.iter().find(|r| r.summary == format!("c{:03}", 300 + i)).unwrap();
        let start = folded.iter().find(|r| r.summary == format!("c{i:03}")).unwrap();
        assert!(merge.bottom.iter().any(|e| e.from == merge.col && e.kind == line), "merge {i}");
        assert!(start.top.iter().any(|e| e.to == start.col && e.kind == line), "start {i}");
    }
    // Pages of the folded rows are the same rows.
    let mut paged = repo.log(0, 3, LogScope::All).unwrap();
    paged.extend(repo.log(3, 1000, LogScope::All).unwrap());
    assert_eq!(paged, folded);

    // One open again, then one folded alone.
    repo.set_folds(true, vec![tip(2)]);
    let rows = repo.log(0, 1000, LogScope::All).unwrap();
    assert!(branch(2).iter().all(|id| ids(&rows).contains(id)) && !ids(&rows).contains(&tip(1)));
    repo.set_folds(false, vec![tip(3)]);
    let rows = repo.log(0, 1000, LogScope::All).unwrap();
    assert_eq!(rows.len(), 4 * n - 2);
    assert!(!ids(&rows).contains(&tip(3)));

    // Expanding restores the very same rows, lanes and all.
    repo.set_folds(false, vec![]);
    assert_eq!(repo.log(0, 1000, LogScope::All).unwrap(), open_rows);

    // The branch HEAD is on never folds.
    git(&dir, &["switch", "-q", "--detach", &branch(1)[0]]);
    repo.set_folds(true, vec![]);
    let rows = repo.log(0, 1000, LogScope::All).unwrap();
    assert!(ids(&rows).contains(&branch(1)[0]) && !ids(&rows).contains(&tip(2)));
    assert_eq!(rows.iter().find(|r| r.is_head).unwrap().fold, None, "nothing to fold it into");
    std::fs::remove_dir_all(&dir).unwrap();
}
