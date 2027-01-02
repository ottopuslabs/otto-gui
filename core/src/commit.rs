//! Commit and amend through `git commit`: hooks, signing and commit templates behave as configured.

use crate::{
    CoreError, RepoHandle,
    hook::git_commit,
    ops::git,
    write::argv,
};

#[uniffi::export]
impl RepoHandle {
    /// Commits the index. With `amend`, replaces HEAD (an empty message keeps HEAD's message).
    /// Undo puts the branch back and leaves the changes staged.
    pub fn commit(&self, message: String, amend: bool) -> Result<(), CoreError> {
        if message.trim().is_empty() && !amend {
            return Err(CoreError::coded("empty_message", &[], "Commit message is empty"));
        }
        self.mutate(if amend { "Amend Commit" } else { "Commit" }, |dir| {
            let before = git(dir, &["rev-parse", "-q", "--verify", "HEAD"], &[1])?.trim().to_string();
            let branch = git(dir, &["symbolic-ref", "-q", "HEAD"], &[1])?.trim().to_string();
            let mut args = vec!["commit"];
            if amend {
                args.push("--amend");
            }
            if message.trim().is_empty() {
                args.push("--no-edit");
                git_commit(dir, &args, None)?;
            } else {
                args.extend(["-F", "-"]);
                git_commit(dir, &args, Some(&message))?;
            }
            Ok(vec![if before.is_empty() {
                argv(&["update-ref", "-d", &branch]) // first commit: back to an unborn branch
            } else {
                argv(&["reset", "--soft", &before])
            }])
        })
    }

    /// Full message of HEAD, to prefill amend. Empty before the first commit.
    pub fn head_message(&self) -> Result<String, CoreError> {
        let dir = self.workdir_path()?;
        Ok(git(&dir, &["log", "-1", "--format=%B"], &[128]).unwrap_or_default().trim_end().to_string())
    }
}
