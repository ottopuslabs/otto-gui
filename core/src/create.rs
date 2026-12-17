//! Repositories that don't exist on this machine yet: clone one, or start one in a folder.

use std::{fs, path::Path};

use crate::{CoreError, ops::git_write};

/// Clones `url` into a new folder inside `parent` and returns that folder's path.
/// git removes what it downloaded if the clone fails.
#[uniffi::export]
pub fn clone_repo(url: String, parent: String) -> Result<String, CoreError> {
    let url = url.trim();
    let name = folder_name(url).ok_or_else(|| CoreError::Git { msg: "Enter the repository's address".into() })?;
    fs::create_dir_all(&parent).map_err(CoreError::git)?;
    git_write(Path::new(&parent), &["clone", "--", url, name], None)?;
    Ok(Path::new(&parent).join(name).display().to_string())
}

/// `git init` in an existing folder; the files in it stay as they are, uncommitted.
#[uniffi::export]
pub fn init_repo(path: String) -> Result<(), CoreError> {
    git_write(Path::new(&path), &["init"], None).map(drop)
}

/// The folder git itself would pick: the last part of the address, without ".git".
fn folder_name(url: &str) -> Option<&str> {
    let url = url.trim_end_matches('/');
    let url = url.strip_suffix("/.git").unwrap_or(url); // a local repository's own .git
    let last = url.rsplit(|c| matches!(c, '/' | ':') || cfg!(windows) && c == '\\').next()?;
    let name = last.strip_suffix(".git").unwrap_or(last);
    (!name.is_empty() && name != "." && name != "..").then_some(name)
}

#[cfg(test)]
mod tests {
    use super::folder_name;

    #[test]
    fn folder_names_follow_git() {
        for (url, name) in [
            ("https://github.com/you/repo.git", Some("repo")),
            ("https://github.com/you/repo/", Some("repo")),
            ("git@github.com:you/repo.git", Some("repo")),
            ("host:repo", Some("repo")),
            ("/Users/me/dev/thing/.git", Some("thing")),
            ("https://example.com/..", None),
            ("", None),
        ] {
            assert_eq!(folder_name(url), name, "{url}");
        }
    }
}
