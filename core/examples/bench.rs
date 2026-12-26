//! Times what Otto does on a large repository: `cargo run --release --example bench -- <repo>`.
//! Prints a markdown table (median and minimum in ms). Edits one tracked file in the repository
//! and restores it before exiting; refuses a repository with uncommitted changes.

use std::{fs, path::Path, process::Command, time::Instant};

use otto_core::{AppEnvironment, EnvironmentSource, EnvironmentPick, LogScope, RepoHandle};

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

/// RepoModel.readEverything() in App/Sources/Otto/OttoApp.swift: all reads at once; the history, tags
/// and checkpoints only when a ref has moved (`shown` is the version they were last read for).
fn refresh(repo: &RepoHandle, limit: u32, shown: Option<u64>) {
    std::thread::scope(|s| {
        s.spawn(|| repo.head_name().unwrap());
        s.spawn(|| repo.status().unwrap());
        s.spawn(|| repo.operation_state().unwrap());
        s.spawn(|| repo.undo_label());
        s.spawn(|| repo.stashes().unwrap());
        s.spawn(|| repo.branches().unwrap());
        s.spawn(|| repo.worktrees().unwrap());
        s.spawn(|| repo.ai_enabled().unwrap());
        if shown != Some(repo.refs_version().unwrap()) {
            s.spawn(move || repo.log(0, limit, SCOPE).unwrap());
            s.spawn(|| repo.tags().unwrap());
            s.spawn(|| repo.checkpoints().unwrap());
        }
    });
}

/// The reads of a refresh one by one, then together.
fn refreshes(path: &str, repo: &RepoHandle) -> Vec<Row> {
    let open = || RepoHandle::open(path.into()).unwrap(); // a new handle has walked nothing yet
    let shown = repo.refs_version().ok();
    let name = |n: &str| format!("read: {n}");
    vec![
        (name("head_name"), time(RUNS, || repo.head_name().unwrap())),
        (name("status"), time(RUNS, || repo.status().unwrap())),
        (name("operation_state"), time(RUNS, || repo.operation_state().unwrap())),
        (name("undo_label"), time(RUNS, || repo.undo_label())),
        (name("stashes"), time(RUNS, || repo.stashes().unwrap())),
        (name("branches"), time(RUNS, || repo.branches().unwrap())),
        (name("worktrees"), time(RUNS, || repo.worktrees().unwrap())),
        (name("ai_enabled"), time(RUNS, || repo.ai_enabled().unwrap())),
        (name("refs_version"), time(RUNS, || repo.refs_version().unwrap())),
        (name("tags"), time(RUNS, || repo.tags().unwrap())),
        (name("checkpoints"), time(RUNS, || repo.checkpoints().unwrap())),
        ("**refresh**, history changed, 500 rows".into(), time(RUNS, || refresh(&open(), 500, None))),
        ("**refresh**, history changed, 5,000 rows".into(), time(RUNS, || refresh(&open(), 5_000, None))),
        ("**refresh**, no ref moved".into(), time(RUNS, || refresh(repo, 500, shown))),
    ]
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
    let new = || RepoHandle::open(path.clone()).unwrap();
    rows.push(("log first page (limit 500), first time".into(), time(RUNS, || new().log(0, 500, SCOPE).unwrap())));
    rows.push(("log first page, again".into(), time(RUNS, || repo.log(0, 500, SCOPE).unwrap())));
    rows.push(("log 5,000 rows, again".into(), time(RUNS, || repo.log(0, 5_000, SCOPE).unwrap())));
    rows.push(("log 50,000 down (limit 500), first time".into(), time(RUNS, || new().log(50_000, 500, SCOPE).unwrap())));
    rows.push(("log 50,000 down, again".into(), time(RUNS, || repo.log(50_000, 500, SCOPE).unwrap())));
    rows.extend(refreshes(&path, &repo));
    // The app asks for 1000 results.
    rows.push(("search_commits, common word (\"fix\")".into(), time(RUNS, || repo.search_commits("fix".into(), SCOPE, 1000).unwrap())));
    rows.push(("search_commits, no match".into(), time(RUNS, || repo.search_commits("qzxjkvw".into(), SCOPE, 1000).unwrap())));

    // Releases & Environments: the newest release, candidate and an older line, and a branch.
    let branch = repo.branches().unwrap().first().map(|b| format!("refs/heads/{}", b.name)).unwrap_or("refs/heads/none".into());
    let tags = |pattern: &str| EnvironmentSource::Tags { pattern: pattern.into() };
    let views: Vec<EnvironmentPick> = [tags("v*"), tags("v*-rc*"), tags("v2.4*"), EnvironmentSource::Branch { name: branch }]
        .map(|source| EnvironmentPick { environment: AppEnvironment { app: String::new(), name: String::new(), source }, release: None })
        .into();
    let places = |repo: &RepoHandle, compare: bool| repo.branch_places(views.clone(), 200, compare.then(Default::default)).unwrap();
    rows.push(("branch_places, first time".into(), time(RUNS, || places(&new(), false))));
    rows.push(("branch_places, again".into(), time(RUNS, || places(&repo, false))));
    rows.push(("branch_places, changes compared, first time".into(), time(1, || places(&new(), true))));
    rows.push(("branch_places, changes compared, again".into(), time(RUNS, || places(&repo, true))));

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
