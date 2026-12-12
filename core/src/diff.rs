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
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct Hunk {
    /// The `@@ -a,b +c,d @@ context` line.
    pub header: String,
    pub lines: Vec<DiffLine>,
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
    for line in unified.lines() {
        if let Some(rest) = line.strip_prefix("@@ ") {
            // "-a[,b] +c[,d] @@ ..."
            let mut nums = rest.split(' ').take(2).map(|r| r[1..].split(',').next().unwrap_or("0").parse().unwrap_or(0));
            (old, new) = (nums.next().unwrap_or(0), nums.next().unwrap_or(0));
            diff.hunks.push(Hunk { header: line.to_string(), lines: Vec::new() });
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
            None => (LineKind::Context, ""), // some tools strip the space on empty context lines
            _ => continue,                   // "\ No newline at end of file"
        };
        let (o, n) = match kind {
            LineKind::Added => (None, Some(new)),
            LineKind::Removed => (Some(old), None),
            LineKind::Context => (Some(old), Some(new)),
        };
        old += o.is_some() as u32;
        new += n.is_some() as u32;
        hunk.lines.push(DiffLine { kind, old_line: o, new_line: n, text: text.to_string() });
        count += 1;
    }
    diff
}

#[cfg(test)]
mod tests {
    use super::*;
    use LineKind::*;

    fn l(kind: LineKind, old_line: Option<u32>, new_line: Option<u32>, text: &str) -> DiffLine {
        DiffLine { kind, old_line, new_line, text: text.into() }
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
        assert_eq!(d.hunks[1].lines, vec![l(Context, Some(10), Some(10), "x"), l(Added, None, Some(11), "y")]);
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
