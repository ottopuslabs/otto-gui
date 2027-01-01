//! Conflicts that are not a plain "both changed a line": a file deleted on one side,
//! files without markers, stale or broken input, and operations that can't start or finish.

mod common;

use std::{fs, path::PathBuf};

use common::*;
use otto_core::{ConflictFile, OperationKind, RepoHandle, Side};

/// main and `feature` both start from `files`; then `feature` runs `theirs` and main `ours`.
fn diverge(name: &str, files: &[(&str, &str)], theirs: impl Fn(&std::path::Path), ours: impl Fn(&std::path::Path)) -> (PathBuf, std::sync::Arc<RepoHandle>) {
    let tmp = fresh_repo(name);
    git(&tmp, &["config", "merge.conflictStyle", "merge"]);
    for (f, c) in files {
        fs::write(tmp.join(f), c).unwrap();
    }
    git(&tmp, &["add", "."]);
    git(&tmp, &["commit", "-q", "-m", "base"]);
    git(&tmp, &["switch", "-q", "-c", "feature"]);
    theirs(&tmp);
    git(&tmp, &["add", "-A"]);
    git(&tmp, &["commit", "-q", "-m", "feature change"]);
    git(&tmp, &["switch", "-q", "main"]);
    ours(&tmp);
    git(&tmp, &["add", "-A"]);
    git(&tmp, &["commit", "-q", "-m", "main change"]);
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    (tmp, repo)
}

/// main deleted f.txt, feature changed it.
fn deleted_by_us(name: &str) -> (PathBuf, std::sync::Arc<RepoHandle>) {
    diverge(name, &[("f.txt", "1\n2\n3\n"), ("keep.txt", "k\n")], |d| fs::write(d.join("f.txt"), "1\nfeature\n3\n").unwrap(), |d| fs::remove_file(d.join("f.txt")).unwrap())
}

#[test]
fn deleted_on_our_side_keep_theirs_or_accept_the_deletion() {
    let (tmp, repo) = deleted_by_us("cf-del-ours");
    repo.merge("feature".into()).unwrap();
    assert_eq!(repo.operation_state().unwrap().unwrap().conflicted, vec!["f.txt".to_string()]);

    // Taking their side brings the file back with their content; undo restores the conflict.
    repo.resolve_side("f.txt".into(), Side::Theirs).unwrap();
    assert_eq!(fs::read_to_string(tmp.join("f.txt")).unwrap(), "1\nfeature\n3\n");
    assert!(repo.operation_state().unwrap().unwrap().conflicted.is_empty());
    repo.undo().unwrap();
    assert_eq!(repo.operation_state().unwrap().unwrap().conflicted, vec!["f.txt".to_string()]);

    // Taking ours means the file stays deleted, and the merge can be finished.
    repo.resolve_side("f.txt".into(), Side::Ours).unwrap();
    assert!(!tmp.join("f.txt").exists());
    repo.continue_operation().unwrap();
    assert_eq!(repo.operation_state().unwrap(), None);
    assert!(git_out(&tmp, &["ls-files"]).trim() == "keep.txt");
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn deleted_on_their_side_ours_is_kept_and_theirs_deletes() {
    let (tmp, repo) = diverge(
        "cf-del-theirs",
        &[("f.txt", "1\n2\n3\n")],
        |d| fs::remove_file(d.join("f.txt")).unwrap(),
        |d| fs::write(d.join("f.txt"), "1\nmain\n3\n").unwrap(),
    );
    repo.merge("feature".into()).unwrap();
    assert_eq!(repo.operation_state().unwrap().unwrap().conflicted, vec!["f.txt".to_string()]);
    repo.resolve_side("f.txt".into(), Side::Theirs).unwrap();
    assert!(!tmp.join("f.txt").exists(), "their side has no file, so taking it deletes");
    repo.undo().unwrap();
    assert_eq!(fs::read_to_string(tmp.join("f.txt")).unwrap(), "1\nmain\n3\n", "undo brings our file back too");
    repo.resolve_side("f.txt".into(), Side::Ours).unwrap();
    assert_eq!(fs::read_to_string(tmp.join("f.txt")).unwrap(), "1\nmain\n3\n");
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn a_file_without_markers_has_no_regions_and_cannot_be_resolved_by_region() {
    // The surviving file of a delete/modify conflict has no markers at all.
    let (tmp, repo) = deleted_by_us("cf-nomarkers");
    repo.merge("feature".into()).unwrap();
    assert_eq!(repo.conflict_regions("f.txt".into()).unwrap(), vec![]);
    assert_eq!(repo.conflict_file("f.txt".into()).unwrap().regions, vec![]);
    let e = repo.resolve_regions("f.txt".into(), vec!["x\n".into()]).unwrap_err().to_string();
    assert!(e.contains("changed since"), "{e}");
    assert_eq!(repo.operation_state().unwrap().unwrap().conflicted, vec!["f.txt".to_string()], "still conflicted");
    assert!(repo.conflict_regions("missing.txt".into()).is_err());

    // The user can still accept it as it is.
    repo.mark_resolved("f.txt".into()).unwrap();
    assert!(repo.operation_state().unwrap().unwrap().conflicted.is_empty());
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn deletion_can_be_marked_resolved_by_removing_the_file() {
    let (tmp, repo) = deleted_by_us("cf-markdel");
    repo.merge("feature".into()).unwrap();
    fs::remove_file(tmp.join("f.txt")).unwrap();
    repo.mark_resolved("f.txt".into()).unwrap();
    assert!(repo.operation_state().unwrap().unwrap().conflicted.is_empty());
    repo.continue_operation().unwrap();
    assert!(!tmp.join("f.txt").exists());
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn resolving_a_file_that_is_not_in_conflict_is_refused() {
    let (tmp, repo) = deleted_by_us("cf-notconflicted");
    repo.merge("feature".into()).unwrap();
    for e in [
        repo.resolve_side("keep.txt".into(), Side::Ours).unwrap_err(),
        repo.resolve_regions("keep.txt".into(), vec![]).unwrap_err(),
        repo.mark_resolved("keep.txt".into()).unwrap_err(),
    ] {
        assert!(e.to_string().contains("no conflict to resolve"), "{e}");
    }
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn stale_or_marker_laden_resolutions_leave_the_file_untouched() {
    let (tmp, repo) = diverge("cf-stale", &[("f.txt", "a\nshared\nz\n")], |d| fs::write(d.join("f.txt"), "a\nfeature\nz\n").unwrap(), |d| fs::write(d.join("f.txt"), "a\nmain\nz\n").unwrap());
    repo.merge("feature".into()).unwrap();
    let before = fs::read_to_string(tmp.join("f.txt")).unwrap();

    let e = repo.resolve_regions("f.txt".into(), vec!["<<<<<<< HEAD\nx\n".into()]).unwrap_err().to_string();
    assert!(e.contains("conflict markers"), "{e}");
    // The file has one region; two resolutions mean the UI showed an older version of it.
    let e = repo.resolve_regions("f.txt".into(), vec!["x\n".into(), "y\n".into()]).unwrap_err().to_string();
    assert!(e.contains("changed since"), "{e}");
    assert_eq!(fs::read_to_string(tmp.join("f.txt")).unwrap(), before);
    assert_eq!(repo.operation_state().unwrap().unwrap().conflicted, vec!["f.txt".to_string()]);
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn damaged_markers_are_reported_not_guessed() {
    let (tmp, repo) = diverge("cf-damaged", &[("f.txt", "a\nshared\nz\n")], |d| fs::write(d.join("f.txt"), "a\nfeature\nz\n").unwrap(), |d| fs::write(d.join("f.txt"), "a\nmain\nz\n").unwrap());
    repo.merge("feature".into()).unwrap();
    let path = tmp.join("f.txt");
    let text = fs::read_to_string(&path).unwrap();
    // The user deleted the closing marker while editing by hand.
    let cut = text.replace(">>>>>>> feature\n", "");
    fs::write(&path, &cut).unwrap();
    assert!(repo.conflict_regions("f.txt".into()).is_err());
    assert!(repo.resolve_regions("f.txt".into(), vec!["x\n".into()]).is_err());
    assert_eq!(fs::read_to_string(&path).unwrap(), cut, "nothing was rewritten");
    // A lone leftover marker also blocks marking it resolved.
    fs::write(&path, "a\n>>>>>>> feature\nz\n").unwrap();
    assert!(repo.mark_resolved("f.txt".into()).unwrap_err().to_string().contains("still has conflict markers"));
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn bytes_outside_the_regions_survive_crlf_and_diff3() {
    let (tmp, repo) = diverge(
        "cf-crlf",
        &[("f.txt", "head\r\nshared\r\ntail without newline")],
        |d| fs::write(d.join("f.txt"), "head\r\nfeature\r\ntail without newline").unwrap(),
        |d| fs::write(d.join("f.txt"), "head\r\nmain\r\ntail without newline").unwrap(),
    );
    git(&tmp, &["config", "merge.conflictStyle", "diff3"]);
    repo.merge("feature".into()).unwrap();
    let regions = repo.conflict_regions("f.txt".into()).unwrap();
    assert_eq!(regions.len(), 1);
    assert_eq!(regions[0].base.as_deref(), Some("shared\r\n"));
    assert_eq!((regions[0].ours.as_str(), regions[0].theirs.as_str()), ("main\r\n", "feature\r\n"));
    repo.resolve_regions("f.txt".into(), vec!["both\r\n".into()]).unwrap();
    assert_eq!(fs::read(tmp.join("f.txt")).unwrap(), b"head\r\nboth\r\ntail without newline");
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn a_result_is_written_as_shown_and_undo_brings_the_conflict_back() {
    let (tmp, repo) = diverge(
        "cf-text",
        &[("f.txt", "head\r\nshared\r\ntail without newline")],
        |d| fs::write(d.join("f.txt"), "head\r\nfeature\r\ntail without newline").unwrap(),
        |d| fs::write(d.join("f.txt"), "head\r\nmain\r\ntail without newline").unwrap(),
    );
    repo.merge("feature".into()).unwrap();
    let source = repo.conflict_file("f.txt".into()).unwrap().source;
    assert_eq!(source.as_bytes(), fs::read(tmp.join("f.txt")).unwrap());

    // Edited outside the conflict too, with a tab and a character outside ASCII.
    let text = "HEAD\r\nboth\r\n\tçay\ntail without newline";
    repo.resolve_text("f.txt".into(), source, text.into()).unwrap();
    assert_eq!(fs::read(tmp.join("f.txt")).unwrap(), text.as_bytes());
    assert!(repo.operation_state().unwrap().unwrap().conflicted.is_empty());
    repo.undo().unwrap();
    assert_eq!(repo.operation_state().unwrap().unwrap().conflicted, vec!["f.txt".to_string()]);
    assert_eq!(repo.conflict_regions("f.txt".into()).unwrap()[0].ours, "main\r\n");
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn a_result_is_refused_when_the_file_changed_or_markers_are_left() {
    let (tmp, repo) = diverge("cf-text-stale", &[("f.txt", "a\nshared\nz\n")], |d| fs::write(d.join("f.txt"), "a\nfeature\nz\n").unwrap(), |d| fs::write(d.join("f.txt"), "a\nmain\nz\n").unwrap());
    repo.merge("feature".into()).unwrap();
    let source = repo.conflict_file("f.txt".into()).unwrap().source;
    let e = repo.resolve_text("f.txt".into(), source.clone(), source.clone()).unwrap_err().to_string();
    assert!(e.contains("conflict markers"), "{e}");

    // An agent edits the file, outside the conflict, while its result is being written.
    let edited = source.replace("a\n", "agent\n");
    fs::write(tmp.join("f.txt"), &edited).unwrap();
    let e = repo.resolve_text("f.txt".into(), source, "a\nx\nz\n".into()).unwrap_err().to_string();
    assert!(e.contains("changed since"), "{e}");
    assert_eq!(fs::read_to_string(tmp.join("f.txt")).unwrap(), edited, "the other edit is kept");
    assert_eq!(repo.operation_state().unwrap().unwrap().conflicted, vec!["f.txt".to_string()]);
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn operations_that_cannot_start_or_finish_say_why() {
    let (tmp, repo) = deleted_by_us("cf-ops");
    assert!(repo.continue_operation().unwrap_err().to_string().contains("No merge or rebase in progress"));
    assert!(repo.abort_operation().unwrap_err().to_string().contains("No merge or rebase in progress"));
    assert_eq!(repo.operation_state().unwrap(), None);

    repo.merge("feature".into()).unwrap();
    assert!(repo.merge("feature".into()).unwrap_err().to_string().contains("in progress"), "no second operation on top");
    assert!(repo.rebase("feature".into()).unwrap_err().to_string().contains("in progress"));
    assert!(repo.continue_operation().unwrap_err().to_string().contains("Resolve all conflicts"));

    // Abort restores the tree as it was before the merge, deleted file and all.
    repo.abort_operation().unwrap();
    assert_eq!(repo.operation_state().unwrap(), None);
    assert_eq!(git_out(&tmp, &["status", "--porcelain"]), "");
    assert!(!tmp.join("f.txt").exists());
    assert!(repo.merge("no-such-branch".into()).is_err());
    assert_eq!(repo.operation_state().unwrap(), None, "a failed start is not an operation in progress");
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn a_conflicting_cherry_pick_is_reported_as_such_and_can_be_aborted() {
    let (tmp, repo) = deleted_by_us("cf-pick");
    let pick = git_out(&tmp, &["rev-parse", "feature"]).trim().to_string();
    repo.cherry_pick(vec![pick]).unwrap();
    let state = repo.operation_state().unwrap().unwrap();
    assert_eq!((state.kind, state.conflicted), (OperationKind::CherryPick, vec!["f.txt".to_string()]));
    repo.abort_operation().unwrap();
    assert_eq!(repo.operation_state().unwrap(), None);
    assert!(!tmp.join("f.txt").exists());
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn undoing_a_resolved_deletion_stops_at_a_later_commit() {
    // A stash leaves conflicts without a merge in progress, so only HEAD tells that time moved on.
    let tmp = fresh_repo("conflict-stash-deleted");
    commit_file(&tmp, "f", "1\n", "base");
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    fs::write(tmp.join("f"), "stashed\n").unwrap();
    repo.stash("mine".into(), vec![]).unwrap();
    git(&tmp, &["rm", "-q", "f"]);
    git(&tmp, &["commit", "-q", "-m", "delete f"]);
    repo.apply_stash(repo.stashes().unwrap()[0].id.clone(), false).unwrap();
    repo.resolve_side("f".into(), Side::Ours).unwrap();
    assert!(!tmp.join("f").exists());

    git(&tmp, &["commit", "-q", "--allow-empty", "-m", "later"]);
    assert!(repo.undo().is_err());
    assert!(!tmp.join("f").exists());
    assert_eq!(git_out(&tmp, &["ls-files", "-u"]), "");
}

/// The file with every conflict decided for `side`, and what the other side changed by itself taken out.
fn without_the_others_changes(file: &ConflictFile, side: Side) -> String {
    let mut out = String::new();
    for (t, text) in file.texts.iter().enumerate() {
        let text: Vec<u16> = text.encode_utf16().collect();
        let mut from = 0;
        for c in file.changes.iter().filter(|c| c.text as usize == t) {
            let to = c.at as usize + c.after.encode_utf16().count();
            assert_eq!(String::from_utf16(&text[c.at as usize..to]).unwrap(), c.after);
            if c.side != side {
                out += &String::from_utf16(&text[from..c.at as usize]).unwrap();
                out += &c.before;
                from = to;
            }
        }
        out += &String::from_utf16(&text[from..]).unwrap();
        out += file.regions.get(t).map_or("", |r| if side == Side::Ours { &r.ours } else { &r.theirs });
    }
    out
}

#[test]
fn what_one_side_changed_outside_the_conflicts_can_be_told_and_left_out() {
    let base = "1\r\n2\r\nshared\r\n4\r\n5\r\n6\r\n7";
    let (tmp, repo) = diverge(
        "cf-sides",
        &[(".gitattributes", "*.txt text eol=crlf\n"), ("f.txt", base)],
        |d| fs::write(d.join("f.txt"), "1\r\n2\r\nfeature\r\n4\r\n5\r\nnew\r\n6\r\n7").unwrap(),
        |d| fs::write(d.join("f.txt"), "one\r\n2\r\nmain\r\n4\r\n6\r\n7").unwrap(),
    );
    repo.merge("feature".into()).unwrap();
    let file = repo.conflict_file("f.txt".into()).unwrap();
    assert_eq!(without_the_others_changes(&file, Side::Ours), "one\r\n2\r\nmain\r\n4\r\n6\r\n7");
    assert_eq!(without_the_others_changes(&file, Side::Theirs), "1\r\n2\r\nfeature\r\n4\r\n5\r\nnew\r\n6\r\n7");
    let first = &file.changes[0];
    assert_eq!((first.side, first.before.as_str(), first.after.as_str()), (Side::Ours, "1\r\n", "one\r\n"));
    fs::remove_dir_all(&tmp).unwrap();
}
