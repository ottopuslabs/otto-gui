//! AI proposals for conflict regions. Nothing is written: the user reviews each proposal and
//! resolves the file with resolve_regions(), which splices only the regions.

use std::path::Path;

use serde_json::{Value, json};

use crate::{
    CoreError, RepoHandle,
    ai::{self, AgentKind},
    conflicts::{ConflictRegion, has_markers, regions},
    ops::git,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum Confidence {
    High,
    Medium,
    Low,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct Proposal {
    /// Replacement text for the region; None when the agent's answer was unusable (see `error`).
    pub resolution: Option<String>,
    pub explanation: String,
    pub confidence: Confidence,
    pub error: Option<String>,
}

pub(crate) fn prompt(path: &str, regions: &[ConflictRegion], ours_log: &str, theirs_log: &str) -> String {
    let mut p = format!(
        "Resolve the merge conflicts in `{path}`.\n\
         For each conflict, write the code that should replace the whole conflict region: combine the intent \
         of both sides when they are compatible; when one side clearly supersedes the other, use that side verbatim.\n\
         Rules:\n\
         - Return only the replacement for the region itself. Do not repeat the context lines shown before or after it.\n\
         - Never include conflict markers (<<<<<<<, =======, >>>>>>>).\n\
         - Keep the file's indentation style and end the replacement with a newline like the sides do.\n\
         - explanation: one or two sentences on what you kept and why.\n\
         - confidence: high when the result is clearly right, low when a human should decide.\n\n\
         Commits on our side ({ours}) touching this file:\n{ol}\n\
         Commits on their side ({theirs}) touching this file:\n{tl}\n",
        ours = regions.first().map(|r| r.ours_label.as_str()).unwrap_or("ours"),
        theirs = regions.first().map(|r| r.theirs_label.as_str()).unwrap_or("theirs"),
        ol = if ours_log.trim().is_empty() { "(none found)\n" } else { ours_log },
        tl = if theirs_log.trim().is_empty() { "(none found)\n" } else { theirs_log },
    );
    for (i, r) in regions.iter().enumerate() {
        p.push_str(&format!("\n### Conflict id {i}\n--- context before ---\n{}--- ours ({}) ---\n{}", r.before, r.ours_label, r.ours));
        if let Some(base) = &r.base {
            p.push_str(&format!("--- base (common ancestor) ---\n{base}"));
        }
        p.push_str(&format!("--- theirs ({}) ---\n{}--- context after ---\n{}--- end of conflict {i} ---\n", r.theirs_label, r.theirs, r.after));
    }
    p
}

fn schema() -> Value {
    json!({
        "type": "object",
        "properties": {
            "resolutions": {
                "type": "array",
                "items": {
                    "type": "object",
                    "properties": {
                        "id": { "type": "integer" },
                        "resolution": { "type": "string" },
                        "explanation": { "type": "string" },
                        "confidence": { "type": "string", "enum": ["high", "medium", "low"] }
                    },
                    "required": ["id", "resolution", "explanation", "confidence"]
                }
            }
        },
        "required": ["resolutions"]
    })
}

/// Makes a model's replacement fit the region: drop echoed context lines, match line endings
/// and the trailing newline. Errors when markers remain.
pub(crate) fn fit(region: &ConflictRegion, text: &str) -> Result<String, String> {
    if has_markers(text) {
        return Err("The proposal still contains conflict markers".into());
    }
    let mut lines: Vec<&str> = text.split_inclusive('\n').collect();
    let in_sides = |l: &str| region.ours.lines().chain(region.theirs.lines()).any(|s| s.trim_end() == l.trim_end());
    let last_before = region.before.lines().rev().find(|l| !l.trim().is_empty());
    let first_after = region.after.lines().find(|l| !l.trim().is_empty());
    if let (Some(first), Some(ctx)) = (lines.first(), last_before)
        && first.trim_end() == ctx.trim_end()
        && !in_sides(first)
    {
        lines.remove(0);
    }
    if let (Some(last), Some(ctx)) = (lines.last(), first_after)
        && last.trim_end() == ctx.trim_end()
        && !in_sides(last)
    {
        lines.pop();
    }
    let mut out: String = lines.concat();
    let sides = [&region.ours, &region.theirs];
    if sides.iter().any(|s| s.ends_with('\n')) && !out.is_empty() && !out.ends_with('\n') {
        out.push('\n');
    }
    if sides.iter().any(|s| s.contains("\r\n")) && !out.contains("\r\n") {
        out = out.replace('\n', "\r\n");
    }
    Ok(out)
}

fn side_log(dir: &Path, range: &str, path: &str) -> String {
    git(dir, &["log", "-n", "10", "--format=- %s", range, "--", path], &[128]).unwrap_or_default()
}

#[uniffi::export]
impl RepoHandle {
    /// One proposal per conflict region of `path`, from `agent`. Changes nothing.
    pub fn propose_resolutions(&self, path: String, agent: AgentKind) -> Result<Vec<Proposal>, CoreError> {
        let dir = self.workdir_path()?;
        ai::guard(&dir, &[&path])?;
        let text = std::fs::read_to_string(dir.join(&path)).map_err(|e| CoreError::Git { msg: format!("{path}: {e}") })?;
        let regions = regions(&text)?;
        if regions.is_empty() {
            return Err(CoreError::coded("no_markers", &[&path], format!("{path} has no conflict markers")));
        }
        let theirs = ["MERGE_HEAD", "REBASE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD"]
            .into_iter()
            .find(|h| git(&dir, &["rev-parse", "-q", "--verify", h], &[]).is_ok())
            .unwrap_or("HEAD");
        let p = prompt(&path, &regions, &side_log(&dir, &format!("{theirs}..HEAD"), &path), &side_log(&dir, &format!("HEAD..{theirs}"), &path));
        let answer = ai::ask(&agent, &p, &schema())?;
        let items = answer["resolutions"].as_array().cloned().unwrap_or_default();
        Ok(regions
            .iter()
            .enumerate()
            .map(|(i, region)| {
                let item = items.iter().find(|it| it["id"].as_u64() == Some(i as u64));
                let explanation = item.and_then(|it| it["explanation"].as_str()).unwrap_or("").to_string();
                let confidence = match item.and_then(|it| it["confidence"].as_str()) {
                    Some("high") => Confidence::High,
                    Some("medium") => Confidence::Medium,
                    _ => Confidence::Low,
                };
                let fitted = match item.and_then(|it| it["resolution"].as_str()) {
                    Some(text) => fit(region, text),
                    None => Err("The agent skipped this conflict".into()),
                };
                match fitted {
                    Ok(r) => Proposal { resolution: Some(r), explanation, confidence, error: None },
                    Err(e) => Proposal { resolution: None, explanation, confidence: Confidence::Low, error: Some(e) },
                }
            })
            .collect())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn region(before: &str, ours: &str, theirs: &str, after: &str) -> ConflictRegion {
        ConflictRegion {
            ours: ours.into(),
            base: None,
            theirs: theirs.into(),
            ours_label: "HEAD".into(),
            theirs_label: "feature".into(),
            before: before.into(),
            after: after.into(),
        }
    }

    #[test]
    fn fit_strips_echoed_context_and_matches_line_endings() {
        let r = region("fn main() {\n", "    a();\n", "    b();\n", "}\n");
        assert_eq!(fit(&r, "fn main() {\n    a();\n    b();\n}\n").unwrap(), "    a();\n    b();\n");
        assert_eq!(fit(&r, "    a();\n    b();").unwrap(), "    a();\n    b();\n", "trailing newline added");
        assert!(fit(&r, "<<<<<<< HEAD\n    a();\n").is_err());
        let crlf = region("x\r\n", "a\r\n", "b\r\n", "y\r\n");
        assert_eq!(fit(&crlf, "a\nb\n").unwrap(), "a\r\nb\r\n");
        // A line that is in one of the sides is real content even if it matches the context.
        let dup = region("}\n", "}\n", "x\n", "");
        assert_eq!(fit(&dup, "}\nx\n").unwrap(), "}\nx\n");
    }

    #[test]
    fn prompt_lists_every_region_with_labels_and_history() {
        let regions = vec![region("ctx\n", "ours\n", "theirs\n", "after\n"), region("", "o2\n", "t2\n", "")];
        let p = prompt("src/app.py", &regions, "- Type hints\n", "");
        for needle in ["`src/app.py`", "Conflict id 0", "Conflict id 1", "--- ours (HEAD) ---\nours\n", "--- theirs (feature) ---\ntheirs\n", "- Type hints", "(none found)"] {
            assert!(p.contains(needle), "missing {needle:?}");
        }
    }
}
