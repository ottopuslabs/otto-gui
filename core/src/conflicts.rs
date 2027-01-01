//! Merge conflicts: what operation is in progress, the conflict regions of a file, and resolving
//! them region by region (bytes outside the regions are never touched) or file by file.

use std::path::Path;

use crate::{
    CoreError, RepoHandle,
    hook::git_commit,
    ops::{git, git_write},
    side_changes::{self, SideChange},
    write::argv,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum OperationKind {
    Merge,
    Rebase,
    CherryPick,
    Revert,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct OperationState {
    pub kind: OperationKind,
    /// Files that still have conflicts.
    pub conflicted: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ConflictRegion {
    pub ours: String,
    /// Present when the file uses diff3 / zdiff3 markers.
    pub base: Option<String>,
    pub theirs: String,
    /// Marker labels, e.g. "HEAD" and "feature/login".
    pub ours_label: String,
    pub theirs_label: String,
    /// Up to CONTEXT lines around the region, for display and for the AI prompt.
    pub before: String,
    pub after: String,
}

/// A conflicted file whole: `texts[0]`, `regions[0]`, `texts[1]`, … `texts[n]`. The texts merged
/// cleanly; there is always one more of them than regions.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ConflictFile {
    /// The file as it was read, markers and all: resolve_text() refuses when it is no longer that.
    pub source: String,
    pub texts: Vec<String>,
    pub regions: Vec<ConflictRegion>,
    /// What only one side changed in the texts, in order.
    #[uniffi(default = [])]
    pub changes: Vec<SideChange>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum Side {
    Ours,
    Theirs,
}

const CONTEXT: usize = 20;

enum Segment {
    Text(String),
    Region(ConflictRegion),
}

/// Splits `text` into plain text and conflict regions. Line endings are kept as they are.
// ponytail: assumes the default 7-character markers; a custom conflict-marker-size attribute isn't read.
fn parse(text: &str) -> Result<Vec<Segment>, CoreError> {
    let bad = || CoreError::Git { msg: "Couldn't read the conflict markers in this file".into() };
    let marker = |l: &str, m: &str| l.strip_prefix(m).is_some_and(|r| r.is_empty() || r.starts_with([' ', '\r', '\n']));
    let label = |l: &str| l[7..].trim().to_string();
    let mut segments = Vec::new();
    let mut plain = String::new();
    let mut lines = text.split_inclusive('\n');
    while let Some(line) = lines.next() {
        if !marker(line, "<<<<<<<") {
            plain.push_str(line);
            continue;
        }
        let ours_label = label(line);
        let (mut ours, mut base, mut theirs) = (String::new(), None::<String>, String::new());
        let mut part = 0; // 0 ours, 1 base, 2 theirs
        let theirs_label = loop {
            let l = lines.next().ok_or_else(bad)?;
            if marker(l, "<<<<<<<") {
                return Err(bad()); // nested
            } else if part == 0 && marker(l, "|||||||") {
                (part, base) = (1, Some(String::new()));
            } else if part < 2 && marker(l, "=======") {
                part = 2;
            } else if part == 2 && marker(l, ">>>>>>>") {
                break label(l);
            } else {
                match part {
                    0 => ours.push_str(l),
                    1 => base.as_mut().unwrap().push_str(l),
                    _ => theirs.push_str(l),
                }
            }
        };
        segments.push(Segment::Text(std::mem::take(&mut plain)));
        segments.push(Segment::Region(ConflictRegion { ours, base, theirs, ours_label, theirs_label, before: String::new(), after: String::new() }));
    }
    segments.push(Segment::Text(plain));
    // Context: tail of the text before each region, head of the text after it.
    for i in 0..segments.len() {
        if let Segment::Region(_) = segments[i] {
            let before = match &segments[i - 1] { Segment::Text(t) => last_lines(t), _ => String::new() };
            let after = match segments.get(i + 1) { Some(Segment::Text(t)) => first_lines(t), _ => String::new() };
            if let Segment::Region(r) = &mut segments[i] {
                (r.before, r.after) = (before, after);
            }
        }
    }
    Ok(segments)
}

fn last_lines(t: &str) -> String {
    let lines: Vec<&str> = t.split_inclusive('\n').collect();
    lines[lines.len().saturating_sub(CONTEXT)..].concat()
}

fn first_lines(t: &str) -> String {
    t.split_inclusive('\n').take(CONTEXT).collect()
}

pub(crate) fn file(text: &str) -> Result<ConflictFile, CoreError> {
    let mut file = ConflictFile { source: text.into(), texts: Vec::new(), regions: Vec::new(), changes: Vec::new() };
    for s in parse(text)? {
        match s {
            Segment::Text(t) => file.texts.push(t),
            Segment::Region(r) => file.regions.push(r),
        }
    }
    Ok(file)
}

pub(crate) fn regions(text: &str) -> Result<Vec<ConflictRegion>, CoreError> {
    Ok(parse(text)?.into_iter().filter_map(|s| match s { Segment::Region(r) => Some(r), _ => None }).collect())
}

/// Replaces each region with its resolution; everything else is copied byte for byte.
pub(crate) fn splice(text: &str, resolutions: &[String]) -> Result<String, CoreError> {
    let segments = parse(text)?;
    let count = segments.iter().filter(|s| matches!(s, Segment::Region(_))).count();
    if count != resolutions.len() {
        return Err(CoreError::Git { msg: "The file changed since its conflicts were shown; reload and try again".into() });
    }
    let mut res = resolutions.iter();
    Ok(segments.into_iter().map(|s| match s { Segment::Text(t) => t, Segment::Region(_) => res.next().unwrap().clone() }).collect())
}

pub(crate) fn has_markers(text: &str) -> bool {
    text.split_inclusive('\n').any(|l| l.starts_with("<<<<<<<") || l.starts_with(">>>>>>>"))
}

pub(crate) fn operation(git_dir: &Path) -> Option<OperationKind> {
    let has = |p: &str| git_dir.join(p).exists();
    if has("rebase-merge") || has("rebase-apply") {
        Some(OperationKind::Rebase)
    } else if has("MERGE_HEAD") {
        Some(OperationKind::Merge)
    } else if has("CHERRY_PICK_HEAD") {
        Some(OperationKind::CherryPick)
    } else if has("REVERT_HEAD") {
        Some(OperationKind::Revert)
    } else {
        None
    }
}

pub(crate) fn verb(kind: OperationKind) -> &'static str {
    match kind {
        OperationKind::Merge => "merge",
        OperationKind::Rebase => "rebase",
        OperationKind::CherryPick => "cherry-pick",
        OperationKind::Revert => "revert",
    }
}

pub(crate) fn head(dir: &Path) -> Result<String, CoreError> {
    Ok(git(dir, &["rev-parse", "HEAD"], &[])?.trim().to_string())
}

pub(crate) fn conflicted(dir: &Path) -> Result<Vec<String>, CoreError> {
    Ok(git(dir, &["diff", "--name-only", "--diff-filter=U"], &[])?.lines().map(String::from).collect())
}

/// Undo for a resolution: put the conflict back, but only while the same operation is still
/// in progress. The guard fails afterwards, so a stale entry is dropped instead of writing
/// conflict markers into a tree that is no longer merging. A stash or a single file's change leaves
/// conflicts without an operation; undo() itself then checks that nothing was committed since.
fn recreate_conflict(kind: Option<OperationKind>, path: &str, stages: &[u8]) -> Vec<Vec<String>> {
    let marker = kind.map(|k| match k {
        OperationKind::Merge => "MERGE_HEAD",
        OperationKind::Rebase => "REBASE_HEAD",
        OperationKind::CherryPick => "CHERRY_PICK_HEAD",
        OperationKind::Revert => "REVERT_HEAD",
    });
    let guard = marker.map(|m| argv(&["rev-parse", "-q", "--verify", m]));
    // `checkout -m` re-merges, which needs all three versions. When one side deleted the file only
    // the index entries can be put back, and the file the surviving side left in the working tree.
    let restore = match stages {
        [1, 3] => vec![argv(&["update-index", "--unresolve", "--", path]), argv(&["checkout", "--theirs", "--", path])],
        [1, 2] => vec![argv(&["update-index", "--unresolve", "--", path]), argv(&["checkout", "--ours", "--", path])],
        _ => vec![argv(&["checkout", "-m", "--", path])],
    };
    guard.into_iter().chain(restore).collect()
}

/// The index stages (1 base, 2 ours, 3 theirs) the conflicted `path` has.
fn is_unmerged(dir: &Path, path: &str) -> Result<Vec<u8>, CoreError> {
    let listed = git(dir, &["ls-files", "--unmerged", "--", path], &[])?;
    let mut stages: Vec<u8> = listed.lines().filter_map(|l| l.split_whitespace().nth(2)?.parse().ok()).collect();
    stages.dedup();
    if stages.is_empty() {
        return Err(CoreError::coded("no_conflict", &[path], format!("{path} has no conflict to resolve")));
    }
    Ok(stages)
}

fn in_progress(git_dir: &Path) -> Result<OperationKind, CoreError> {
    operation(git_dir).ok_or_else(|| CoreError::coded("no_operation", &[], "No merge or rebase in progress"))
}

#[uniffi::export]
impl RepoHandle {
    /// The merge / rebase / cherry-pick / revert in progress, if any.
    pub fn operation_state(&self) -> Result<Option<OperationState>, CoreError> {
        let dir = self.workdir_path()?;
        Ok(match operation(&self.git_dir_path()) {
            Some(kind) => Some(OperationState { kind, conflicted: conflicted(&dir)? }),
            None => None,
        })
    }

    /// Conflict regions of `path` as it is in the working tree now.
    pub fn conflict_regions(&self, path: String) -> Result<Vec<ConflictRegion>, CoreError> {
        let text = std::fs::read_to_string(self.workdir_path()?.join(&path)).map_err(|e| CoreError::Git { msg: format!("{path}: {e}") })?;
        regions(&text)
    }

    /// The whole of `path` as it is in the working tree now, cut at its conflicts.
    pub fn conflict_file(&self, path: String) -> Result<ConflictFile, CoreError> {
        let dir = self.workdir_path()?;
        let text = std::fs::read_to_string(dir.join(&path)).map_err(|e| CoreError::Git { msg: format!("{path}: {e}") })?;
        let mut file = file(&text)?;
        file.changes = side_changes::of(&dir, &path, &file);
        Ok(file)
    }

    /// Replaces the file's conflict regions with `resolutions` (one per region, in order),
    /// keeps every other byte, and marks the file resolved. Undo brings the conflict back.
    pub fn resolve_regions(&self, path: String, resolutions: Vec<String>) -> Result<(), CoreError> {
        if resolutions.iter().any(|r| has_markers(r)) {
            return Err(CoreError::coded("resolution_markers", &[], "A resolution still contains conflict markers"));
        }
        let kind = operation(&self.git_dir_path());
        self.mutate(&format!("Resolve {path}"), |dir| {
            let stages = is_unmerged(dir, &path)?;
            let file = dir.join(&path);
            let text = std::fs::read_to_string(&file).map_err(|e| CoreError::Git { msg: format!("{path}: {e}") })?;
            let resolved = splice(&text, &resolutions)?;
            std::fs::write(&file, resolved).map_err(|e| CoreError::Git { msg: format!("{path}: {e}") })?;
            git_write(dir, &["add", "--", &path], None)?;
            Ok(recreate_conflict(kind, &path, &stages))
        })
    }

    /// Writes `text` as the whole of `path`, byte for byte, and marks the file resolved. `source` is what
    /// conflict_file() read: when the file is something else by now, nothing is written. Undo brings the
    /// conflict back.
    pub fn resolve_text(&self, path: String, source: String, text: String) -> Result<(), CoreError> {
        if has_markers(&text) {
            return Err(CoreError::coded("resolution_markers", &[], "A resolution still contains conflict markers"));
        }
        let kind = operation(&self.git_dir_path());
        self.mutate(&format!("Resolve {path}"), |dir| {
            let stages = is_unmerged(dir, &path)?;
            let file = dir.join(&path);
            let failed = |e: std::io::Error| CoreError::Git { msg: format!("{path}: {e}") };
            if std::fs::read(&file).map_err(failed)? != source.as_bytes() {
                return Err(CoreError::coded("conflict_changed", &[&path], format!("{path} changed since its conflicts were shown; reload it and try again")));
            }
            std::fs::write(&file, &text).map_err(failed)?;
            git_write(dir, &["add", "--", &path], None)?;
            Ok(recreate_conflict(kind, &path, &stages))
        })
    }

    /// Takes the whole file from one side. If that side deleted the file, it is removed.
    pub fn resolve_side(&self, path: String, side: Side) -> Result<(), CoreError> {
        let kind = operation(&self.git_dir_path());
        self.mutate(&format!("Resolve {path}"), |dir| {
            let stages = is_unmerged(dir, &path)?;
            let stage = if side == Side::Ours { "2" } else { "3" };
            let listed = git(dir, &["ls-files", "-u", "--", &path], &[])?;
            let present = listed.lines().any(|l| l.split_whitespace().nth(2) == Some(stage));
            if present {
                let flag = if side == Side::Ours { "--ours" } else { "--theirs" };
                git_write(dir, &["checkout", flag, "--", &path], None)?;
                git_write(dir, &["add", "--", &path], None)?;
            } else {
                git_write(dir, &["rm", "-q", "--", &path], None)?;
            }
            Ok(recreate_conflict(kind, &path, &stages))
        })
    }

    /// Marks a file resolved after it was edited by hand (or by an agent). Refuses while markers remain.
    pub fn mark_resolved(&self, path: String) -> Result<(), CoreError> {
        let kind = operation(&self.git_dir_path());
        self.mutate(&format!("Resolve {path}"), |dir| {
            let stages = is_unmerged(dir, &path)?;
            if dir.join(&path).exists() {
                let text = std::fs::read_to_string(dir.join(&path)).unwrap_or_default();
                if has_markers(&text) {
                    return Err(CoreError::coded("still_markers", &[&path], format!("{path} still has conflict markers")));
                }
            }
            git_write(dir, &["add", "-A", "--", &path], None)?;
            Ok(recreate_conflict(kind, &path, &stages))
        })
    }

    /// Merges `branch` into the current branch. Conflicts are not an error: the merge stops and
    /// operation_state() lists them. Undo aborts a stopped merge or resets a finished one.
    pub fn merge(&self, branch: String) -> Result<(), CoreError> {
        let git_dir = self.git_dir_path();
        self.mutate(&format!("Merge {branch}"), |dir| {
            let before = head(dir)?;
            none_in_progress(&git_dir)?;
            conflicts_are_fine(dir, git_write(dir, &["merge", "--no-edit", &branch], None))?;
            Ok(undo_start(&git_dir, OperationKind::Merge, &before))
        })
    }

    /// Rebases the current branch onto `onto`. Conflicts stop it like merge().
    pub fn rebase(&self, onto: String) -> Result<(), CoreError> {
        let git_dir = self.git_dir_path();
        self.mutate(&format!("Rebase onto {onto}"), |dir| {
            let before = head(dir)?;
            none_in_progress(&git_dir)?;
            conflicts_are_fine(dir, git_write(dir, &["rebase", &onto], None))?;
            Ok(undo_start(&git_dir, OperationKind::Rebase, &before))
        })
    }

    /// Continues the operation once every conflict is resolved (merge commits keep git's message).
    /// A rebase that stops on the next commit's conflicts is not an error.
    pub fn continue_operation(&self) -> Result<(), CoreError> {
        let git_dir = self.git_dir_path();
        let kind = in_progress(&git_dir)?;
        self.mutate(&format!("Continue {}", verb(kind)), |dir| {
            if !conflicted(dir)?.is_empty() {
                return Err(CoreError::coded("resolve_all_first", &[], "Resolve all conflicts first"));
            }
            let before = match kind {
                // The branch tip before the rebase started: undo goes all the way back.
                OperationKind::Rebase => std::fs::read_to_string(git_dir.join("rebase-merge/orig-head"))
                    .or_else(|_| std::fs::read_to_string(git_dir.join("rebase-apply/orig-head")))
                    .map(|s| s.trim().to_string())
                    .unwrap_or_default(),
                _ => head(dir)?,
            };
            let result = match kind {
                // strip: without an editor git would leave its "# Conflicts:" list in the message.
                OperationKind::Merge => git_commit(dir, &["commit", "--no-edit", "--cleanup=strip"], None),
                _ => git_commit(dir, &[verb(kind), "--continue"], None),
            };
            conflicts_are_fine(dir, result)?;
            // Finished: undoable back to `before`. Stopped again: abort is the way out.
            Ok(if operation(&git_dir).is_none() && !before.is_empty() { vec![argv(&["reset", "--keep", &before])] } else { vec![] })
        })
    }

    /// Abandons the operation and restores the state from before it. Not undoable.
    pub fn abort_operation(&self) -> Result<(), CoreError> {
        let git_dir = self.git_dir_path();
        let kind = in_progress(&git_dir)?;
        self.mutate(&format!("Abort {}", verb(kind)), |dir| {
            git_write(dir, &[verb(kind), "--abort"], None)?;
            Ok(vec![])
        })
    }
}

/// git exits non-zero when it stops on conflicts; that is a normal outcome here. Anything else, such
/// as a failing hook or signature, is passed on, also while a merge is in progress.
pub(crate) fn conflicts_are_fine(dir: &Path, result: Result<String, CoreError>) -> Result<(), CoreError> {
    match result {
        Ok(_) => Ok(()),
        Err(_) if !conflicted(dir)?.is_empty() => Ok(()),
        Err(e) => Err(e),
    }
}

/// Starting a second operation fails in git with the first one's conflicts still there, which
/// conflicts_are_fine() would take for its own.
pub(crate) fn none_in_progress(git_dir: &Path) -> Result<(), CoreError> {
    match operation(git_dir) {
        Some(kind) => Err(CoreError::coded("finish_first", &[verb(kind)], format!("Finish or abort the {} in progress first", verb(kind)))),
        None => Ok(()),
    }
}

pub(crate) fn undo_start(git_dir: &Path, kind: OperationKind, before: &str) -> Vec<Vec<String>> {
    if operation(git_dir).is_some() { vec![argv(&[verb(kind), "--abort"])] } else { vec![argv(&["reset", "--keep", before])] }
}

#[cfg(test)]
mod tests {
    use super::*;

    const FILE: &str = "a\n<<<<<<< HEAD\nours 1\n=======\ntheirs 1\n>>>>>>> feature\nmid\r\n<<<<<<< HEAD\nours 2\n||||||| base\nbase 2\n=======\n>>>>>>> feature\nz";

    #[test]
    fn parses_regions_with_labels_base_and_context() {
        let r = regions(FILE).unwrap();
        assert_eq!(r.len(), 2);
        assert_eq!((r[0].ours.as_str(), r[0].theirs.as_str(), r[0].base.as_deref()), ("ours 1\n", "theirs 1\n", None));
        assert_eq!((r[0].ours_label.as_str(), r[0].theirs_label.as_str()), ("HEAD", "feature"));
        assert_eq!((r[0].before.as_str(), r[0].after.as_str()), ("a\n", "mid\r\n"));
        assert_eq!((r[1].ours.as_str(), r[1].base.as_deref(), r[1].theirs.as_str()), ("ours 2\n", Some("base 2\n"), ""));
        assert_eq!(r[1].after, "z");
    }

    #[test]
    fn a_file_is_its_texts_around_its_regions() {
        let f = file(FILE).unwrap();
        assert_eq!(f.texts, ["a\n", "mid\r\n", "z"]);
        assert_eq!(f.regions, regions(FILE).unwrap());
        let joined = format!("{}X\n{}{}", f.texts[0], f.texts[1], f.texts[2]); // the second resolved to nothing
        assert_eq!(joined, splice(FILE, &["X\n".into(), "".into()]).unwrap(), "what the view shows is what Resolve File writes");
        assert_eq!(file("plain\n").unwrap(), ConflictFile { source: "plain\n".into(), texts: vec!["plain\n".into()], regions: vec![], changes: vec![] });
    }

    #[test]
    fn splice_keeps_everything_outside_regions() {
        assert_eq!(splice(FILE, &["X\n".into(), "".into()]).unwrap(), "a\nX\nmid\r\nz");
        assert!(splice(FILE, &["only one".into()]).is_err(), "region count must match");
        assert!(regions("<<<<<<< a\nx\n<<<<<<< b\n").is_err(), "nested markers");
        assert!(regions("<<<<<<< a\nx\n=======\n").is_err(), "unterminated");
        assert!(regions("text with ======= inside\n").unwrap().is_empty());
        assert!(has_markers("x\n<<<<<<< HEAD\n") && !has_markers("=======\n"));
    }
}
