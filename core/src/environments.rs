//! Environments: names for the branches and release tags that stand for where the code runs, such as a
//! test pool or an app's production. Set up once per repository, in its git config.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

use crate::{
    CoreError, RepoHandle,
    ops::{git, git_write},
};

const KEY: &str = "otto.environments";

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize, uniffi::Record)]
pub struct AppEnvironment {
    /// The app it belongs to, in a repository that ships several. Empty: all of them.
    pub app: String,
    pub name: String,
    pub source: EnvironmentSource,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize, uniffi::Enum)]
pub enum EnvironmentSource {
    /// A branch by its full name, "refs/remotes/origin/test/pool".
    Branch { name: String },
    /// The newest tag that matches, where `*` stands for anything: "web/v*". Release candidates and other
    /// pre-releases only count when the pattern names them: "web/v*-rc*".
    Tags { pattern: String },
}

/// An environment as the user looks at it.
#[derive(Debug, Clone, PartialEq, Eq, Hash, uniffi::Record)]
pub struct EnvironmentPick {
    pub environment: AppEnvironment,
    /// One of its releases instead of the newest.
    pub release: Option<String>,
}

/// Whether `text` matches `pattern`, in which `*` stands for any characters or none.
fn matches(pattern: &str, text: &str) -> bool {
    let Some((first, rest)) = pattern.split_once('*') else { return pattern == text };
    let Some(mut text) = text.strip_prefix(first) else { return false };
    let mut parts: Vec<&str> = rest.split('*').collect();
    let last = parts.pop().unwrap_or_default();
    for part in parts {
        match text.find(part) {
            Some(at) => text = &text[at + part.len()..],
            None => return false,
        }
    }
    text.ends_with(last)
}

/// "v2.5.0-rc.1" and the like: a release that isn't one yet.
pub(crate) fn is_prerelease(tag: &str) -> bool {
    const WORDS: [&str; 9] = ["rc", "alpha", "beta", "pre", "preview", "dev", "snapshot", "nightly", "canary"];
    let words = tag.split(|c: char| !c.is_ascii_alphabetic()).map(str::to_ascii_lowercase);
    words.into_iter().any(|w| WORDS.contains(&w.as_str()))
}

/// Whether `tag` is a release of the environment with `pattern`.
pub(crate) fn is_release(pattern: &str, tag: &str) -> bool {
    // Only what `*` stands for: an app can itself be called "preview".
    let fixed = pattern.split('*').next().unwrap_or_default();
    let varies = tag.strip_prefix(fixed).unwrap_or(tag);
    matches(pattern, tag) && (!is_prerelease(varies) || is_prerelease(&pattern[fixed.len()..]))
}

/// The start of a release tag and its version: "web/v" and "2.4.6-rc.1".
pub(crate) fn version(tag: &str) -> Option<(&str, &str)> {
    let at = tag.char_indices().map(|(i, _)| i).find(|&i| {
        let numbers: Vec<&str> = tag[i..].split(['-', '+']).next().unwrap_or_default().split('.').collect();
        numbers.len() >= 2 && numbers.iter().all(|n| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit()))
    })?;
    Some(tag.split_at(at))
}

/// The app a release tag's start names: "web/v" is of "web", "v" of none.
fn app(start: &str) -> String {
    let separators = ['/', '-', '_', '@'];
    let named = start.strip_suffix(['v', 'V']).filter(|s| s.is_empty() || s.ends_with(separators)).unwrap_or(start);
    named.trim_end_matches(separators).trim_start_matches('@').to_string()
}

/// The name to suggest for a branch that looks shared between people testing.
pub(crate) fn shared(branch: &str) -> Option<&'static str> {
    const NAMES: [(&str, &[&str]); 5] = [
        ("Test pool", &["pool"]),
        ("Test", &["test", "testing", "qa"]),
        ("Integration", &["integration"]),
        ("Staging", &["staging", "stage", "uat"]),
        ("Pre-production", &["preprod", "preproduction"]),
    ];
    // At most a folder and a name: "feature/test/button" is somebody's work.
    let words: Vec<String> = branch.to_ascii_lowercase().split(['/', '-', '_']).map(String::from).collect();
    if words.len() > 2 {
        return None;
    }
    let named = |list: &[&str]| words.iter().all(|w| ["test", "env", "environment", "release", "app"].contains(&w.as_str()) || list.contains(&w.as_str()));
    if words.concat() == "preprod" || words.concat() == "preproduction" {
        return Some("Pre-production");
    }
    NAMES.iter().find(|(_, list)| words.iter().any(|w| list.contains(&w.as_str())) && named(list)).map(|(name, _)| *name)
}

fn suggest(branches: &[String], tags: &[String]) -> Vec<AppEnvironment> {
    let environment = |app: &str, name: &str, source| AppEnvironment { app: app.into(), name: name.into(), source };
    let mut found: Vec<AppEnvironment> = Vec::new();
    for full in branches {
        let short = full.strip_prefix("refs/heads/").or_else(|| full.strip_prefix("refs/remotes/")?.split_once('/').map(|(_, b)| b));
        let Some((short, name)) = short.and_then(|s| Some((s, shared(s)?))) else { continue };
        // The copy on the remote is the one that gets deployed, and the one others see.
        let on_remote = full.starts_with("refs/heads/") && branches.iter().any(|b| b.strip_prefix("refs/remotes/").and_then(|b| b.split_once('/')).is_some_and(|(_, b)| b == short));
        if !on_remote {
            let taken = found.iter().any(|e| e.name == name);
            found.push(environment("", if taken { short } else { name }, EnvironmentSource::Branch { name: full.clone() }));
        }
    }
    let mut apps: BTreeMap<&str, (bool, bool)> = BTreeMap::new();
    for (start, version) in tags.iter().filter_map(|t| version(t)) {
        let (released, candidates) = apps.entry(start).or_default();
        *released |= !is_prerelease(version);
        *candidates |= version.to_ascii_lowercase().contains("-rc");
    }
    for (start, (released, candidates)) in apps {
        let tags = |end: &str| EnvironmentSource::Tags { pattern: format!("{start}*{end}") };
        if candidates {
            found.push(environment(&app(start), "Release candidate", tags("-rc*")));
        }
        if released {
            found.push(environment(&app(start), "Production", tags("")));
        }
    }
    found
}

#[uniffi::export]
impl RepoHandle {
    /// The environments set up for this repository; None until the user has.
    pub fn environments(&self) -> Result<Option<Vec<AppEnvironment>>, CoreError> {
        let kept = git(&self.workdir_path()?, &["config", "--local", KEY], &[1])?;
        Ok(serde_json::from_str(kept.trim()).ok())
    }

    pub fn set_environments(&self, environments: Vec<AppEnvironment>) -> Result<(), CoreError> {
        let _guard = self.write_lock.lock().unwrap_or_else(|e| e.into_inner());
        let text = serde_json::to_string(&environments).map_err(CoreError::git)?;
        git_write(&self.workdir_path()?, &["config", "--local", KEY, &text], None).map(drop)
    }

    /// Environments that the branches and tags look like: a shared test branch, each app's releases.
    pub fn suggested_environments(&self) -> Result<Vec<AppEnvironment>, CoreError> {
        let refs = git(&self.workdir_path()?, &["for-each-ref", "--format=%(refname)", "refs/heads", "refs/remotes", "refs/tags"], &[])?;
        let (tags, branches): (Vec<String>, Vec<String>) = refs.lines().map(String::from).partition(|r| r.starts_with("refs/tags/"));
        let tags: Vec<String> = tags.iter().map(|t| t["refs/tags/".len()..].to_string()).collect();
        Ok(suggest(&branches, &tags))
    }

    /// The releases a pattern stands for (see `EnvironmentSource::Tags`), newest version first.
    pub fn releases(&self, pattern: String) -> Result<Vec<String>, CoreError> {
        Ok(self.tags()?.into_iter().map(|t| t.name).filter(|t| is_release(&pattern, t)).collect())
    }

    /// When the repository last fetched, in seconds since the Unix epoch.
    pub fn last_fetch(&self) -> Option<i64> {
        let r = self.repo.to_thread_local();
        // Each worktree has its own.
        let at = |dir: &std::path::Path| dir.join("FETCH_HEAD").metadata().ok()?.modified().ok();
        let time = at(r.git_dir()).max(at(r.common_dir()))?;
        time.duration_since(std::time::UNIX_EPOCH).ok().map(|t| t.as_secs() as i64)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn patterns() {
        assert!(matches("web/v*", "web/v2.4.6") && !matches("web/v*", "api/v2.4.6") && !matches("v*", "web/v1"));
        assert!(matches("v*-rc*", "v2.5.0-rc.1") && !matches("v*-rc*", "v2.5.0"));
        assert!(matches("v1", "v1") && !matches("v1", "v12") && matches("*", ""));
        assert!(!matches("a*a", "a"));
        assert!(is_release("v*", "v2.5.0") && !is_release("v*", "v2.5.0-rc.1") && is_release("v*-rc*", "v2.5.0-rc.1"));
        assert!(is_release("preview/v*", "preview/v1.0") && !is_release("preview/v*", "preview/v1.0-beta"));
    }

    #[test]
    fn versions_and_apps() {
        assert_eq!(version("web/v2.4.6-rc.1"), Some(("web/v", "2.4.6-rc.1")));
        assert_eq!(version("@acme/api@1.0.0"), Some(("@acme/api@", "1.0.0")));
        assert_eq!(version("nightly"), None);
        assert_eq!(version("before-refactor-2"), None);
        for (start, name) in [("web/v", "web"), ("v", ""), ("", ""), ("api-v", "api"), ("@acme/api@", "acme/api"), ("dev", "dev")] {
            assert_eq!(app(start), name, "{start}");
        }
    }

    #[test]
    fn suggestions() {
        let all = |list: &[&str]| list.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        let branches = ["refs/heads/main", "refs/heads/test/pool", "refs/remotes/origin/test/pool", "refs/heads/feature/test-button", "refs/remotes/origin/staging"];
        let found = suggest(&all(&branches), &all(&["web/v2.4.5", "web/v2.4.6", "web/v2.5.0-rc.1", "api/v1.0.0", "old"]));
        let shown: Vec<String> = found
            .iter()
            .map(|e| {
                let (EnvironmentSource::Branch { name: from } | EnvironmentSource::Tags { pattern: from }) = &e.source;
                format!("{}|{}|{from}", e.app, e.name)
            })
            .collect();
        assert_eq!(
            shown,
            [
                "|Test pool|refs/remotes/origin/test/pool",
                "|Staging|refs/remotes/origin/staging",
                "api|Production|api/v*",
                "web|Release candidate|web/v*-rc*",
                "web|Production|web/v*",
            ]
        );
    }
}
