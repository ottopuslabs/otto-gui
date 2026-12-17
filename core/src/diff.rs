//! Unified diff parsing. Input is `git diff` output for a single file.

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum LineKind {
    Context,
    Added,
    Removed,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DiffLine {
    pub kind: LineKind,
    pub old_line: Option<u32>,
    pub new_line: Option<u32>,
    pub text: String,
    /// Last line of the file without a trailing newline ("\\ No newline at end of file").
    pub no_eol: bool,
    /// The line ends in \r\n. Kept out of `text`, put back in patches.
    pub crlf: bool,
    /// Changed parts of a removed/added line paired with its counterpart (byte offsets into `text`).
    pub spans: Vec<Span>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct Span {
    pub start: u32,
    pub len: u32,
}

/// One row of a side-by-side view: indices into `Hunk::lines` for the old (left) and new (right) side.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct SplitRow {
    pub left: Option<u32>,
    pub right: Option<u32>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct Hunk {
    /// The `@@ -a,b +c,d @@ context` line.
    pub header: String,
    pub lines: Vec<DiffLine>,
    /// Side-by-side rows: context on both sides, removed lines paired with the added lines after them.
    pub split: Vec<SplitRow>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FileDiff {
    pub binary: bool,
    /// Hunks were cut off after MAX_LINES lines so huge generated files can't stall the UI.
    pub truncated: bool,
    pub hunks: Vec<Hunk>,
}

pub const MAX_LINES: usize = 20_000;

pub fn parse(unified: &str) -> FileDiff {
    let mut diff = FileDiff { binary: false, truncated: false, hunks: Vec::new() };
    let (mut old, mut new, mut count) = (0u32, 0u32, 0usize);
    for line in unified.split_terminator('\n') {
        if let Some(rest) = line.strip_prefix("@@ ") {
            // "-a[,b] +c[,d] @@ ..."
            let mut nums = rest.split(' ').take(2).map(|r| r[1..].split(',').next().unwrap_or("0").parse().unwrap_or(0));
            (old, new) = (nums.next().unwrap_or(0), nums.next().unwrap_or(0));
            diff.hunks.push(Hunk { header: line.trim_end().to_string(), lines: Vec::new(), split: Vec::new() });
            continue;
        }
        if line.starts_with("Binary files ") {
            diff.binary = true;
            continue;
        }
        let Some(hunk) = diff.hunks.last_mut() else { continue }; // file header lines
        if count == MAX_LINES {
            diff.truncated = true;
            break;
        }
        let (kind, text) = match line.split_at_checked(1) {
            Some(("+", t)) => (LineKind::Added, t),
            Some(("-", t)) => (LineKind::Removed, t),
            Some((" ", t)) => (LineKind::Context, t),
            None | Some(("\r", _)) => (LineKind::Context, line), // some tools strip the space on empty context lines
            Some(("\\", _)) => {
                if let Some(last) = hunk.lines.last_mut() {
                    last.no_eol = true;
                }
                continue;
            }
            _ => continue,
        };
        let (o, n) = match kind {
            LineKind::Added => (None, Some(new)),
            LineKind::Removed => (Some(old), None),
            LineKind::Context => (Some(old), Some(new)),
        };
        old += o.is_some() as u32;
        new += n.is_some() as u32;
        let (text, crlf) = text.strip_suffix('\r').map_or((text, false), |t| (t, true));
        hunk.lines.push(DiffLine { kind, old_line: o, new_line: n, text: text.to_string(), no_eol: false, crlf, spans: Vec::new() });
        count += 1;
    }
    for hunk in &mut diff.hunks {
        hunk.split = split_rows(&hunk.lines);
        for row in hunk.split.clone() {
            if let (Some(l), Some(r)) = (row.left, row.right)
                && l != r
            {
                let (old, new) = changed(&hunk.lines[l as usize].text, &hunk.lines[r as usize].text);
                hunk.lines[l as usize].spans = old;
                hunk.lines[r as usize].spans = new;
            }
        }
    }
    diff
}

/// Pairs each run of removed lines with the run of added lines right after it.
fn split_rows(lines: &[DiffLine]) -> Vec<SplitRow> {
    let mut rows = Vec::new();
    let mut i = 0;
    while i < lines.len() {
        if lines[i].kind == LineKind::Context {
            rows.push(SplitRow { left: Some(i as u32), right: Some(i as u32) });
            i += 1;
            continue;
        }
        let removed: Vec<u32> = (i..lines.len()).take_while(|&j| lines[j].kind == LineKind::Removed).map(|j| j as u32).collect();
        i += removed.len();
        let added: Vec<u32> = (i..lines.len()).take_while(|&j| lines[j].kind == LineKind::Added).map(|j| j as u32).collect();
        i += added.len();
        for k in 0..removed.len().max(added.len()) {
            rows.push(SplitRow { left: removed.get(k).copied(), right: added.get(k).copied() });
        }
    }
    rows
}

/// The differing middle of two lines after their common prefix and suffix, widened to whole words.
/// Empty when the lines share nothing (highlighting all of both would only add noise).
fn changed(a: &str, b: &str) -> (Vec<Span>, Vec<Span>) {
    let word = |c: Option<char>| c.is_some_and(|c| c.is_alphanumeric() || c == '_');
    let mut pre = a.char_indices().zip(b.chars()).find(|((_, x), y)| x != y).map_or(a.len().min(b.len()), |((i, _), _)| i);
    while pre > 0 && word(a[..pre].chars().next_back()) && (word(a[pre..].chars().next()) || word(b[pre..].chars().next())) {
        pre -= a[..pre].chars().next_back().map_or(1, char::len_utf8);
    }
    let limit = a.len().min(b.len()) - pre;
    let mut suf = 0;
    for (x, y) in a.chars().rev().zip(b.chars().rev()) {
        if x != y || suf + x.len_utf8() > limit {
            break;
        }
        suf += x.len_utf8();
    }
    while suf > 0 {
        let (ae, be) = (a.len() - suf, b.len() - suf);
        let next = a[ae..].chars().next();
        if !(word(next) && (word(a[..ae].chars().next_back()) || word(b[..be].chars().next_back()))) {
            break;
        }
        suf -= next.map_or(1, char::len_utf8);
    }
    if pre + suf == 0 {
        return (Vec::new(), Vec::new());
    }
    let span = |s: &str| {
        let len = s.len() - suf - pre;
        if len == 0 { Vec::new() } else { vec![Span { start: pre as u32, len: len as u32 }] }
    };
    (span(a), span(b))
}

/// A patch for `git apply --recount` covering one hunk. With `selected` (indices into `hunk.lines`)
/// only those lines change; the rest keep what exists on the side the patch applies to:
/// forward (stage) drops unselected additions and keeps unselected removals as context,
/// reverse (unstage, discard; applied with -R) does the opposite.
// ponytail: paths aren't C-quoted, so names with newlines or quotes won't apply; quote them if that ever matters.
pub fn patch(path: &str, hunk: &Hunk, selected: Option<&[u32]>, reverse: bool) -> String {
    let mut out = format!("diff --git a/{path} b/{path}\n--- a/{path}\n+++ b/{path}\n{}\n", hunk.header);
    for (i, l) in hunk.lines.iter().enumerate() {
        let chosen = selected.is_none_or(|s| s.contains(&(i as u32)));
        let prefix = match (l.kind, chosen) {
            (LineKind::Context, _) => ' ',
            (LineKind::Added, true) => '+',
            (LineKind::Removed, true) => '-',
            (LineKind::Added, false) if reverse => ' ',
            (LineKind::Removed, false) if !reverse => ' ',
            _ => continue,
        };
        out.push(prefix);
        out.push_str(&l.text);
        out.push_str(if l.crlf { "\r\n" } else { "\n" });
        if l.no_eol {
            out.push_str("\\ No newline at end of file\n");
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use LineKind::*;

    fn l(kind: LineKind, old_line: Option<u32>, new_line: Option<u32>, text: &str) -> DiffLine {
        DiffLine { kind, old_line, new_line, text: text.into(), no_eol: false, crlf: false, spans: Vec::new() }
    }

    fn marked(text: &str, spans: &[Span]) -> String {
        let mut out = text.to_string();
        for s in spans.iter().rev() {
            out.insert(s.start as usize + s.len as usize, ']');
            out.insert(s.start as usize, '[');
        }
        out
    }

    #[test]
    fn intraline_changes_widen_to_words() {
        let show = |a: &str, b: &str| {
            let (x, y) = changed(a, b);
            (marked(a, &x), marked(b, &y))
        };
        assert_eq!(show("let a = 1;", "let a = 2;"), ("let a = [1];".into(), "let a = [2];".into()));
        assert_eq!(show("let value = 1;", "let valve = 1;"), ("let [value] = 1;".into(), "let [valve] = 1;".into()));
        assert_eq!(show("foo(a)", "foo(a, b)"), ("foo(a)".into(), "foo(a[, b])".into()));
        assert_eq!(show("çay ve şeker", "çay ve süt"), ("çay ve [şeker]".into(), "çay ve [süt]".into()));
        assert_eq!(show("abc", "xyz"), ("abc".into(), "xyz".into())); // nothing shared: no spans
    }

    #[test]
    fn split_pairs_removed_with_following_added() {
        let d = parse("@@ -1,4 +1,4 @@\n a\n-b\n-c\n+B\n d\n+e\n");
        let rows: Vec<_> = d.hunks[0].split.iter().map(|r| (r.left, r.right)).collect();
        assert_eq!(rows, vec![(Some(0), Some(0)), (Some(1), Some(3)), (Some(2), None), (Some(4), Some(4)), (None, Some(5))]);
        assert!(d.hunks[0].lines[1].spans.is_empty()); // b → B share nothing
    }

    #[test]
    fn parses_hunks_with_line_numbers() {
        let d = parse(
            "diff --git a/f b/f\nindex 1..2 100644\n--- a/f\n+++ b/f\n\
             @@ -1,3 +1,3 @@ fn main\n a\n-b\n+B\n c\n\
             @@ -10 +10,2 @@\n x\n+y\n\\ No newline at end of file\n",
        );
        assert!(!d.binary && !d.truncated);
        assert_eq!(d.hunks.len(), 2);
        assert_eq!(d.hunks[0].header, "@@ -1,3 +1,3 @@ fn main");
        assert_eq!(
            d.hunks[0].lines,
            vec![l(Context, Some(1), Some(1), "a"), l(Removed, Some(2), None, "b"),
                 l(Added, None, Some(2), "B"), l(Context, Some(3), Some(3), "c")]
        );
        let mut y = l(Added, None, Some(11), "y");
        y.no_eol = true;
        assert_eq!(d.hunks[1].lines, vec![l(Context, Some(10), Some(10), "x"), y]);
    }

    #[test]
    fn patch_for_whole_hunk_and_selected_lines() {
        let hunk = Hunk {
            split: Vec::new(),
            header: "@@ -1,2 +1,3 @@".into(),
            lines: vec![l(Context, Some(1), Some(1), "a"), l(Removed, Some(2), None, "b"),
                        l(Added, None, Some(2), "B"), l(Added, None, Some(3), "C")],
        };
        let head = "diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1,2 +1,3 @@\n";
        assert_eq!(patch("f", &hunk, None, false), format!("{head} a\n-b\n+B\n+C\n"));
        // Stage only "+C": "-b" stays as context, "+B" is dropped.
        assert_eq!(patch("f", &hunk, Some(&[3]), false), format!("{head} a\n b\n+C\n"));
        // Unstage / discard only "+C" (applied with -R): "+B" becomes context, "-b" is dropped.
        assert_eq!(patch("f", &hunk, Some(&[3]), true), format!("{head} a\n B\n+C\n"));
    }

    #[test]
    fn binary_and_truncation() {
        assert!(parse("diff --git a/i b/i\nBinary files a/i and b/i differ\n").binary);
        let big = format!("@@ -0,0 +1,{n} @@\n{}", "+x\n".repeat(MAX_LINES + 5), n = MAX_LINES + 5);
        let d = parse(&big);
        assert!(d.truncated);
        assert_eq!(d.hunks[0].lines.len(), MAX_LINES);
    }
}
