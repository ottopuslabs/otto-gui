//! `git` CLI calls. Writes always go through here (hooks, signing, credentials, LFS for free);
//! reads only where git's own output is the contract we need (e.g. diffs that `git apply` must accept).

use std::{path::Path, process::Command};

use crate::CoreError;

/// Runs git in `dir`. Exit codes in `ok` (besides 0) also count as success, e.g. 1 for `diff --no-index`.
pub(crate) fn git(dir: &Path, args: &[&str], ok: &[i32]) -> Result<String, CoreError> {
    let out = Command::new("git")
        .args(["-c", "core.quotepath=false", "-c", "color.ui=false"])
        .args(args)
        .current_dir(dir)
        .env("LC_ALL", "C") // stable, parseable messages
        .env("GIT_OPTIONAL_LOCKS", "0") // never take index.lock for reads while an agent is working
        .output()
        .map_err(|e| CoreError::Git { msg: format!("failed to run git: {e}") })?;
    let code = out.status.code().unwrap_or(-1);
    if code == 0 || ok.contains(&code) {
        Ok(String::from_utf8_lossy(&out.stdout).into_owned())
    } else {
        Err(CoreError::Git { msg: String::from_utf8_lossy(&out.stderr).trim().to_string() })
    }
}
