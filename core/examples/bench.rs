//! Times what Otto does on a large repository: `cargo run --release --example bench -- <repo>`.
//! Prints a markdown table (median and minimum in ms). Edits one tracked file in the repository
//! and restores it before exiting; refuses a repository with uncommitted changes.

use std::{fs, path::Path, process::Command, time::Instant};

use otto_core::{LogScope, RepoHandle};

const RUNS: usize = 5;
const SCOPE: LogScope = LogScope::All; // the app's default

type Row = (String, Vec<f64>);

/// One untimed run first, so every step is measured with a warm file cache.
fn time<T>(runs: usize, mut f: impl FnMut() -> T) -> Vec<f64> {
    f();
    (0..runs)
        .map(|_| {
            let t = Instant::now();
            std::hint::black_box(f());
            t.elapsed().as_secs_f64() * 1000.0
        })
        .collect()
}

/// RepoModel.refresh() in App/Sources/Otto/OttoApp.swift: each call timed, then the sum.
fn refresh(repo: &RepoHandle, limit: u32) -> Vec<Row> {
    let name = |n: &str| format!("refresh {limit} rows: {n}");
    let mut rows = vec![
        (name("head_name"), time(RUNS, || repo.head_name().unwrap())),
        (name("status"), time(RUNS, || repo.status().unwrap())),
        (name("log"), time(RUNS, || repo.log(0, limit, SCOPE).unwrap())),
        (name("tags"), time(RUNS, || repo.tags().unwrap())),
        (name("stashes"), time(RUNS, || repo.stashes().unwrap())),
        (name("undo_label"), time(RUNS, || repo.undo_label())),
        (name("checkpoints"), time(RUNS, || repo.checkpoints().unwrap())),
        (name("branches"), time(RUNS, || repo.branches().unwrap())),
        (name("operation_state"), time(RUNS, || repo.operation_state().unwrap())),
        (name("worktrees"), time(RUNS, || repo.worktrees().unwrap())),
        (name("ai_enabled"), time(RUNS, || repo.ai_enabled().unwrap())),
    ];
    let sums = (0..RUNS).map(|i| rows.iter().map(|(_, t)| t[i]).sum()).collect();
    rows.push((name("**total**"), sums));
    rows
}

fn git(dir: &Path, args: &[&str]) {
    assert!(Command::new("git").args(args).current_dir(dir).status().unwrap().success(), "git {args:?} failed");
}

fn main() {
    let path = std::env::args().nth(1).expect("usage: bench <repository>");
    let dir = Path::new(&path);
    let repo = RepoHandle::open(path.clone()).unwrap();
    assert!(repo.status().unwrap().is_empty(), "the repository has uncommitted changes");
    let tracked = "README.md";
    let original = fs::read_to_string(dir.join(tracked)).unwrap();
    let mut rows: Vec<Row> = Vec::new();

    rows.push(("open + head_name".into(), time(RUNS, || RepoHandle::open(path.clone()).unwrap().head_name().unwrap())));

    fs::write(dir.join(tracked), format!("{original}one more line\n")).unwrap();
    rows.push(("status, one file changed".into(), time(RUNS, || repo.status().unwrap())));
    rows.push(("log first page (limit 500)".into(), time(RUNS, || repo.log(0, 500, SCOPE).unwrap())));
    rows.push(("log 50,000 down (limit 500)".into(), time(RUNS, || repo.log(50_000, 500, SCOPE).unwrap())));
    rows.extend(refresh(&repo, 500));
    rows.extend(refresh(&repo, 5_000));
    // The app asks for 1000 results.
    rows.push(("search_commits, common word (\"fix\")".into(), time(RUNS, || repo.search_commits("fix".into(), SCOPE, 1000).unwrap())));
    rows.push(("search_commits, no match".into(), time(RUNS, || repo.search_commits("qzxjkvw".into(), SCOPE, 1000).unwrap())));

    // Replace the file by lines that share nothing with it: 20,000 changed lines (added + removed).
    let added = 20_000usize.saturating_sub(original.lines().count());
    fs::write(dir.join(tracked), (0..added).map(|i| format!("generated line {i}\n")).collect::<String>()).unwrap();
    let row = repo.status().unwrap().into_iter().find(|r| r.path == tracked).unwrap();
    let truncated = repo.diff_file(row.clone()).unwrap().truncated;
    rows.push(("diff_file, 20,000 changed lines".into(), time(RUNS, || repo.diff_file(row.clone()).unwrap())));
    git(dir, &["checkout", "--", tracked]);
    assert!(!truncated, "the diff was cut off; the number would not be for 20,000 lines");

    println!("| step | median ms | min ms |\n|---|---:|---:|");
    for (name, mut t) in rows {
        t.sort_by(f64::total_cmp);
        println!("| {name} | {:.1} | {:.1} |", t[t.len() / 2], t[0]);
    }
}
