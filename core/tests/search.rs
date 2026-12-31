//! `search_commits`: what matches, in which order, and how a search is cancelled.

mod common;

use std::{fs, thread, time::Duration};

use common::*;
use otto_core::{LogScope, RepoHandle};

/// Commits on `main`, oldest first, as `(author, message)`; one fast-import for any number.
fn linear_history(dir: &std::path::Path, commits: impl Iterator<Item = (String, String)>) {
    let mut stream = String::new();
    for (i, (author, msg)) in commits.enumerate() {
        let from = if i == 0 { String::new() } else { format!("from :{i}\n") };
        let who = format!("{author} <{}@example.com> {} +0000", author.to_lowercase().replace(' ', "."), 1_700_000_000 + i);
        stream += &format!(
            "commit refs/heads/main\nmark :{}\nauthor {who}\ncommitter t <t@t> {} +0000\ndata {}\n{msg}\n{from}\n",
            i + 1,
            1_700_000_000 + i,
            msg.len()
        );
    }
    fast_import(dir, &stream);
}

fn summaries(repo: &RepoHandle, q: &str, scope: LogScope, limit: u32) -> Vec<String> {
    repo.search_commits(q.into(), scope, limit).unwrap().into_iter().map(|r| r.summary).collect()
}

#[test]
fn matches_across_fields_and_non_ascii_text() {
    let tmp = fresh_repo("search-fields");
    linear_history(
        &tmp,
        [
            ("Çağrı Yılmaz", "İstanbul build"),
            ("Ada", "Straße and Σίσυφος"),
            ("Linus", "Kelvin \u{212a} sign"),
            ("Grace", "Plain ASCII, MIXED Case"),
            ("Zoë", "Ünïcode ✓"),
        ]
        .into_iter()
        .map(|(a, m)| (a.to_string(), m.to_string())),
    );
    git(&tmp, &["branch", "release/Ünï-1", "main~4"]);
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let find = |q: &str| summaries(&repo, q, LogScope::All, 100);

    assert_eq!(find("mixed case"), ["Plain ASCII, MIXED Case"]);
    assert_eq!(find("MIXED"), ["Plain ASCII, MIXED Case"]);
    assert_eq!(find("straße"), ["Straße and Σίσυφος"]);
    assert_eq!(find("σίσυφος"), ["Straße and Σίσυφος"]);
    assert_eq!(find("ünï"), ["Ünïcode ✓", "İstanbul build"], "message, and the branch on the other commit");
    assert_eq!(find("✓"), ["Ünïcode ✓"]);
    assert_eq!(find("author:çağrı"), ["İstanbul build"]);
    assert_eq!(find("zoë"), ["Ünïcode ✓"], "author name, lowercased from non-ASCII");
    // The Kelvin sign is a K, and i, ı, İ and I are one letter: in Turkish they pair up differently.
    assert_eq!(find("kelvin"), ["Kelvin \u{212a} sign"]);
    assert_eq!(find("msg:kelvin k sign"), ["Kelvin \u{212a} sign"]);
    for q in ["istanbul", "İstanbul", "ISTANBUL", "İSTANBUL", "ıstanbul", "I\u{307}stanbul"] {
        assert_eq!(find(q), ["İstanbul build"], "{q}");
    }
    // Branch names, ASCII and not.
    assert_eq!(find("branch:ünï-1"), ["İstanbul build"]);
    assert_eq!(find("branch:RELEASE"), ["İstanbul build"]);
    assert_eq!(find("branch:main"), ["Ünïcode ✓"]);
    // Fields: a word in the message is not an author, and the reverse.
    assert!(find("author:istanbul").is_empty() && find("msg:ada").is_empty());
    assert_eq!(find("author:ada"), ["Straße and Σίσυφος"]);
    assert_eq!(find("grace@example.com"), ["Plain ASCII, MIXED Case"]);
    // Hash prefixes.
    let tip = git_out(&tmp, &["rev-parse", "main"]);
    let tip = tip.trim();
    assert_eq!(find(&tip[..10]), ["Ünïcode ✓"]);
    assert_eq!(find(&format!("sha:{}", tip.to_uppercase())), ["Ünïcode ✓"]);
    assert!(find(&format!("msg:{}", &tip[..10])).is_empty());
    // Several hashes come in the order they are given; what is no hash is left out.
    let all: Vec<String> = repo.search_commits("sha:0,1,2,3,4,5,6,7,8,9,a,b,c,d,e,f".into(), LogScope::All, 100).unwrap().into_iter().map(|r| r.id).collect();
    let (first, last) = (&all[0], &all[all.len() - 1]);
    let listed = |q: String| repo.search_commits(q, LogScope::All, 100).unwrap().into_iter().map(|r| r.id).collect::<Vec<_>>();
    assert_ne!(first, last);
    assert_eq!(listed(format!("sha:{} {}", &first[..10], &last[..10])), [first.clone(), last.clone()]);
    assert_eq!(listed(format!("sha: {}, xyz {}", &last[..10], &first[..10])), [last.clone(), first.clone()]);
    assert!(find("sha:xyz").is_empty() && find("   ").is_empty() && find("sha:").is_empty());
    // A prefix of the word as a hash and a word at once: every field counts.
    let id = git_out(&tmp, &["rev-parse", "main~2"]);
    let row = &repo.search_commits(format!("sha:{}", &id.trim()[..7]), LogScope::All, 5).unwrap()[0];
    assert_eq!((row.id.as_str(), row.author.as_str(), row.col, row.is_head), (id.trim(), "Linus", 0, false));
    let row = &repo.search_commits(tip[..7].into(), LogScope::All, 5).unwrap()[0];
    assert_eq!((row.is_head, row.refs.clone()), (true, vec!["main".to_string()]));
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn finds_commits_of_a_merged_branch_in_topo_order() {
    let tmp = fresh_repo("search-merge");
    commit_file(&tmp, "a", "1", "base work");
    git(&tmp, &["switch", "-q", "-c", "topic"]);
    commit_file(&tmp, "b", "1", "topic work 1");
    commit_file(&tmp, "b", "2", "topic work 2");
    git(&tmp, &["switch", "-q", "main"]);
    commit_file(&tmp, "c", "1", "main work");
    git(&tmp, &["merge", "-q", "--no-ff", "-m", "Merge topic work", "topic"]);
    git(&tmp, &["branch", "-q", "-d", "topic"]); // reachable only through the merge now
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();

    let all = summaries(&repo, "work", LogScope::All, 100);
    let log: Vec<_> = repo.log(0, 100, LogScope::All).unwrap().into_iter().map(|r| r.summary).filter(|s| s.contains("work")).collect();
    assert_eq!(all, log, "same order as the history shows");
    assert_eq!(all.len(), 5);
    assert_eq!(summaries(&repo, "topic work 1", LogScope::Current, 100), ["topic work 1"]);
    assert_eq!(summaries(&repo, "work", LogScope::Current, 2), &all[..2], "limit keeps the newest");
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn finds_a_message_as_it_is_shown_and_as_it_begins() {
    let tmp = fresh_repo("search-text");
    let messages = ["GİRİŞ EKRANI IŞIK", "a subject wrapped\nover two lines\n\nbody\r\nhere", "author: keep the name", "u\u{308}ber"];
    linear_history(&tmp, messages.map(|m| ("Ada".to_string(), m.to_string())).into_iter());
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let find = |q: &str| summaries(&repo, q, LogScope::Current, 100);
    assert_eq!(find("giriş ekranı ışık"), ["GİRİŞ EKRANI IŞIK"]);
    assert_eq!(find("wrapped over two"), ["a subject wrapped over two lines"]);
    assert_eq!(find("body here"), ["a subject wrapped over two lines"]);
    assert_eq!(find("author: keep"), ["author: keep the name"]);
    assert_eq!(find("über"), ["u\u{308}ber"]);
    // What the history shows of a commit always finds it.
    for row in repo.log(0, 100, LogScope::Current).unwrap() {
        assert!(find(&row.summary).contains(&row.summary));
    }
    fs::remove_dir_all(&tmp).unwrap();
}

/// More commits than one batch of the search, so the batch borders and the limit are crossed.
const MANY: usize = 9000;

fn many(name: &str) -> (std::path::PathBuf, std::sync::Arc<RepoHandle>) {
    let tmp = fresh_repo(name);
    linear_history(&tmp, (0..MANY).map(|i| (if i % 7 == 0 { "Ada" } else { "Linus" }.to_string(), format!("c{i}{}", if i % 1000 == 3 || i % 4096 == 0 { " marker" } else { "" }))));
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    (tmp, repo)
}

#[test]
fn limit_and_order_hold_across_batches() {
    let (tmp, repo) = many("search-many");
    let expect: Vec<String> = (0..MANY).rev().filter(|i| i % 1000 == 3 || i % 4096 == 0).map(|i| format!("c{i} marker")).collect();
    assert!(expect.len() > 10);
    assert_eq!(summaries(&repo, "marker", LogScope::All, 100_000), expect);
    for limit in [1, 2, 5, 11] {
        assert_eq!(summaries(&repo, "marker", LogScope::All, limit), &expect[..limit as usize], "limit {limit}");
    }
    assert_eq!(summaries(&repo, "msg:C8192", LogScope::All, 10), ["c8192 marker"]);
    assert_eq!(summaries(&repo, "c4095", LogScope::All, 10), ["c4095"]);
    assert_eq!(repo.search_commits("author:ada".into(), LogScope::All, 100_000).unwrap().len(), MANY.div_ceil(7));
    assert!(summaries(&repo, "nothing", LogScope::All, 10).is_empty());
    fs::remove_dir_all(&tmp).unwrap();
}

/// Has `disturb` run over and over beside a search until it ends one. The search may be through before, on a busy
/// machine: then it has everything, never a part.
fn ends_a_search(all: impl Fn() -> usize + Sync, disturb: impl Fn()) {
    for _ in 0..20 {
        let found = thread::scope(|s| {
            let search = s.spawn(&all);
            while !search.is_finished() {
                disturb();
                thread::sleep(Duration::from_micros(200));
            }
            search.join().unwrap()
        });
        if found == 0 {
            return;
        }
        assert_eq!(found, MANY, "a stale search returns nothing, not a partial list");
    }
    panic!("no search was ended");
}

#[test]
fn a_cancelled_search_stops_and_the_next_one_runs() {
    let (tmp, repo) = many("search-cancel");
    let all = || repo.search_commits("c".into(), LogScope::All, 100_000).unwrap().len();
    assert_eq!(all(), MANY);
    ends_a_search(all, || repo.cancel_search());
    assert_eq!(all(), MANY, "cancelling only ends the search that is running");
    // A newer search ends an older one just the same.
    ends_a_search(all, || assert!(repo.search_commits("nothing".into(), LogScope::All, 10).unwrap().is_empty()));
    fs::remove_dir_all(&tmp).unwrap();
}
