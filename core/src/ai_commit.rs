//! AI commit message for the staged changes, in the repository's own style.

use std::{path::Path, sync::Arc};

use serde_json::json;

use crate::{
    CoreError, RepoHandle,
    ai::{self, AgentKind},
    ops::git,
    process::StopSignal,
};

/// Diff budget sent to the agent; larger diffs are cut (the stat still lists every file).
const MAX_DIFF: usize = 60_000;

pub(crate) fn prompt(stat: &str, diff: &str, recent: &str) -> String {
    let cut = if diff.len() > MAX_DIFF {
        let end = (0..=MAX_DIFF).rev().find(|&i| diff.is_char_boundary(i)).unwrap_or(0);
        format!("{}\n[diff truncated]", &diff[..end])
    } else {
        diff.to_string()
    };
    format!(
        "Write a git commit message for the staged changes below.\n\
         - Match the style of the repository's recent subjects (prefixes such as `feat:`, scopes, language, capitalization).\n\
         - Subject: imperative mood, at most 72 characters, no trailing period.\n\
         - Body: why the change was made and anything a reviewer should know, wrapped at 72 columns; \
           empty if the subject says it all. No trailers, no co-author lines.\n\n\
         Recent subjects:\n{}\n\nFiles:\n{stat}\nDiff:\n{cut}",
        if recent.trim().is_empty() { "(none yet)" } else { recent.trim_end() }
    )
}

fn schema() -> serde_json::Value {
    json!({
        "type": "object",
        "properties": { "subject": { "type": "string" }, "body": { "type": "string" } },
        "required": ["subject", "body"]
    })
}

/// A message for the diff between `sides` (`--cached`, or two trees), of `files` only when there are any.
pub(crate) fn suggest(dir: &Path, sides: &[&str], files: &[&str], agent: &AgentKind, stop: &StopSignal) -> Result<String, CoreError> {
    let diff = |options: &[&str]| {
        let only = if files.is_empty() { &[][..] } else { &["--"] };
        git(dir, &[&["diff", "--no-ext-diff", "--no-textconv"], options, sides, only, files].concat(), &[])
    };
    // Both names of a renamed file: the diff shows lines of the old one.
    let names = diff(&["--name-only", "--no-renames", "-z"])?;
    let paths: Vec<&str> = names.split_terminator('\0').collect();
    if paths.is_empty() {
        return Err(CoreError::coded("nothing_staged", &[], "Stage some changes first"));
    }
    ai::guard(dir, &paths)?;
    let recent = git(dir, &["log", "-20", "--format=%s"], &[128]).unwrap_or_default();
    let p = prompt(&diff(&["--stat"])?, &diff(&[])?, &recent);
    let answer = ai::ask_with_timeout(&ai::for_a_short_text(agent), &p, &schema(), ai::TIMEOUT, stop)?;
    let subject = answer["subject"].as_str().unwrap_or("").lines().next().unwrap_or("").trim().to_string();
    if subject.is_empty() {
        return Err(CoreError::coded("empty_subject", &[], "The agent returned an empty subject"));
    }
    let body = answer["body"].as_str().unwrap_or("").trim();
    Ok(if body.is_empty() { subject } else { format!("{subject}\n\n{body}") })
}

#[uniffi::export]
impl RepoHandle {
    /// A commit message for what is staged, written by `agent` until `stop`. Doesn't change anything.
    pub fn suggest_commit_message(&self, agent: AgentKind, stop: Arc<StopSignal>) -> Result<String, CoreError> {
        suggest(&self.workdir_path()?, &["--cached"], &[], &agent, &stop)
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn prompt_includes_style_and_cuts_huge_diffs() {
        let p = super::prompt(" a.rs | 2 +-\n", "+x\n", "feat: one\nfix(ui): two\n");
        assert!(p.contains("feat: one\nfix(ui): two") && p.contains(" a.rs | 2 +-") && p.ends_with("+x\n"));
        assert!(super::prompt("", "", "").contains("(none yet)"));
        let huge = "ü".repeat(super::MAX_DIFF); // multi-byte: the cut must land on a char boundary
        assert!(super::prompt("", &huge, "").ends_with("[diff truncated]"));
    }
}
