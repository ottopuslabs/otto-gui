//! Fixture helpers shared by the topic test files. Each file uses a different subset.
#![allow(dead_code)]

use std::{
    fs,
    path::{Path, PathBuf},
    process::Command,
};

pub fn git(dir: &Path, args: &[&str]) {
    let ok = Command::new("git")
        .args(["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"])
        .args(args)
        .current_dir(dir)
        .status()
        .unwrap()
        .success();
    assert!(ok, "git {args:?} failed");
}

pub fn git_out(dir: &Path, args: &[&str]) -> String {
    String::from_utf8(Command::new("git").args(args).current_dir(dir).output().unwrap().stdout).unwrap()
}

/// A repo in a temp dir. `name` must be unique per test: tests of one file run in parallel.
pub fn fresh_repo(name: &str) -> PathBuf {
    let tmp = std::env::temp_dir().join(format!("otto-{name}-{}", std::process::id()));
    let _ = fs::remove_dir_all(&tmp);
    fs::create_dir_all(&tmp).unwrap();
    git(&tmp, &["init", "-q", "-b", "main"]);
    // Otto commits here itself, and a machine may have no identity (CI).
    // Newer gits tidy up in the background after a commit, and would write into the folder while a test deletes it.
    for kv in [["user.name", "t"], ["user.email", "t@t"], ["commit.gpgsign", "false"], ["core.autocrlf", "false"], ["maintenance.auto", "false"]] {
        git(&tmp, &["config", kv[0], kv[1]]);
    }
    tmp
}

/// Writes `file` and commits it.
pub fn commit_file(dir: &Path, file: &str, content: &str, msg: &str) {
    fs::write(dir.join(file), content).unwrap();
    git(dir, &["add", "--", file]);
    git(dir, &["commit", "-q", "-m", msg]);
}

/// Feeds `git fast-import`: many commits without a process each.
pub fn fast_import(dir: &Path, stream: &str) {
    use std::{io::Write, process::Stdio};
    let mut child = Command::new("git").args(["fast-import", "--quiet"]).current_dir(dir).stdin(Stdio::piped()).spawn().unwrap();
    child.stdin.take().unwrap().write_all(stream.as_bytes()).unwrap();
    assert!(child.wait().unwrap().success(), "git fast-import failed");
}

/// A fake agent: a shell script that reads the prompt on stdin and prints `body`'s answer.
#[cfg(unix)]
pub fn fake_agent(name: &str, body: &str) -> otto_core::AgentKind {
    use std::os::unix::fs::PermissionsExt;
    let path = std::env::temp_dir().join(format!("otto-agent-{name}-{}.sh", std::process::id()));
    fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).unwrap();
    otto_core::AgentKind::Custom { command: path.display().to_string() }
}
