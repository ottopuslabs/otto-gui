//! What git merged into a conflicted file by itself: the changes only one side made, each with the lines
//! it replaced, so that it can be looked at and left out.

use std::path::Path;

use gix::diff::blob::{Algorithm, Diff, InternedInput};

use crate::{
    conflicts::{ConflictFile, ConflictRegion, Side},
    ops::git,
};

/// A change outside the conflicts that only `side` made. git has applied it to the file already.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SideChange {
    pub side: Side,
    /// Which of the file's texts it is in, and where it starts there, in UTF-16 units.
    pub text: u32,
    pub at: u32,
    /// The lines as the other side still has them, and as they are in the text.
    pub before: String,
    pub after: String,
}

/// A change in lines of the merged file: from `start` to `end` within text `text`.
struct Found {
    text: usize,
    start: usize,
    end: usize,
    before: String,
}

/// The changes in `file`, in its order. Empty when a side's version can't be read, e.g. because it deleted the file.
pub(crate) fn of(dir: &Path, path: &str, file: &ConflictFile) -> Vec<SideChange> {
    // With the filters a checkout applies, such as the line endings: as the file in the working tree has them.
    let stage = |n: u8| git(dir, &["cat-file", "--filters", &format!(":{n}:{path}")], &[]).ok().filter(|t| !t.contains('\u{FFFD}'));
    match (stage(2), stage(3)) {
        (Some(ours), Some(theirs)) if !file.regions.is_empty() => between(file, &ours, &theirs),
        _ => vec![],
    }
}

/// With every conflict decided for ours, the file differs from ours only by what theirs changed, and the
/// other way round. What differs from both is neither's: somebody edited the file since.
fn between(file: &ConflictFile, ours: &str, theirs: &str) -> Vec<SideChange> {
    let by_theirs = differences(file, ours, |r| &r.ours);
    let by_ours = differences(file, theirs, |r| &r.theirs);
    let apart = |a: &Found, all: &[Found]| !all.iter().any(|b| a.text == b.text && a.start <= b.end && b.start <= a.end);
    let mut changes: Vec<(Side, &Found)> = by_theirs.iter().filter(|c| apart(c, &by_ours)).map(|c| (Side::Theirs, c)).collect();
    changes.extend(by_ours.iter().filter(|c| apart(c, &by_theirs)).map(|c| (Side::Ours, c)));
    changes.sort_by_key(|(_, c)| (c.text, c.start));
    changes
        .into_iter()
        .map(|(side, c)| {
            let lines: Vec<&str> = file.texts[c.text].split_inclusive('\n').collect();
            let at = lines[..c.start].iter().map(|l| l.encode_utf16().count()).sum::<usize>();
            SideChange { side, text: c.text as u32, at: at as u32, before: c.before.clone(), after: lines[c.start..c.end].concat() }
        })
        .collect()
}

/// Where the merged file, with `part` of each conflict in it, is not what `side` has. Differences that
/// reach into a conflict belong to it and are left out.
fn differences(file: &ConflictFile, side: &str, part: impl Fn(&ConflictRegion) -> &String) -> Vec<Found> {
    let mut lines = Vec::new();
    let mut places = Vec::new(); // each line's text and number in it; None in a conflict
    for (t, text) in file.texts.iter().enumerate() {
        for (n, line) in text.split_inclusive('\n').enumerate() {
            lines.push(line);
            places.push(Some((t, n)));
        }
        for line in file.regions.get(t).map(|r| part(r).split_inclusive('\n')).into_iter().flatten() {
            lines.push(line);
            places.push(None);
        }
    }
    let old: Vec<&str> = side.split_inclusive('\n').collect();
    let mut input = InternedInput::default();
    input.update_before(old.iter().copied());
    input.update_after(lines.iter().copied());
    let mut diff = Diff::compute(Algorithm::Histogram, &input);
    diff.postprocess_lines(&input);
    diff.hunks()
        .filter_map(|h| {
            let (from, to) = (h.after.start as usize, h.after.end as usize);
            let (text, start) = if from < to {
                places[from]?
            } else {
                // Lines that are gone: behind the line before them, or at the start of a text.
                let behind = from.checked_sub(1).and_then(|i| places[i]).map(|(t, n)| (t, n + 1));
                behind.or_else(|| places.get(from).copied().flatten())?
            };
            let whole = places[from..to].iter().all(|p| p.is_some_and(|(t, _)| t == text));
            let before = old[h.before.start as usize..h.before.end as usize].concat();
            whole.then_some(Found { text, start, end: start + to - from, before })
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::conflicts;

    fn merged(text: &str, ours: &str, theirs: &str) -> Vec<(Side, u32, u32, String, String)> {
        between(&conflicts::file(text).unwrap(), ours, theirs).into_iter().map(|c| (c.side, c.text, c.at, c.before, c.after)).collect()
    }

    const CONFLICT: &str = "<<<<<<< HEAD\no\n=======\nt\n>>>>>>> f\n";

    #[test]
    fn each_sides_changes_are_found_with_what_they_replaced() {
        // Ours changed 1 and deleted 7; theirs inserted after the ç and changed 9.
        let file = format!("ONE\nç😀\nnew\n3\n{CONFLICT}5\n6\n8\nNINE");
        let found = merged(&file, "ONE\nç😀\n3\no\n5\n6\n8\n9", "1\nç😀\nnew\n3\nt\n5\n6\n7\n8\nNINE");
        let s = |t: &str| t.to_string();
        assert_eq!(
            found,
            [
                (Side::Ours, 0, 0, s("1\n"), s("ONE\n")),
                (Side::Theirs, 0, 8, s(""), s("new\n")),
                (Side::Ours, 1, 4, s("7\n"), s("")),
                (Side::Theirs, 1, 6, s("9"), s("NINE")),
            ]
        );
    }

    #[test]
    fn what_both_did_or_somebody_edited_since_is_nobodys() {
        let file = format!("BOTH\n2\nhand\n4\n{CONFLICT}5\n");
        assert_eq!(merged(&file, "BOTH\n2\n3\n4\no\n5\n", "BOTH\n2\n3\n4\nt\n5\n"), []);
    }
}
