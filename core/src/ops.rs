//! `git` CLI calls. Writes always go through here (hooks, signing, credentials, LFS for free);
//! reads only where git's own output is the contract we need (e.g. diffs that `git apply` must accept).

use std::{
    ffi::OsStr,
    io::{ErrorKind, Write},
    path::Path,
    process::{Command, Output, Stdio},
    thread::sleep,
    time::Duration,
};

use crate::{
    CoreError,
    ai::user_path,
    process::{self, Ended, StopSignal},
};

/// Runs git in `dir`. Exit codes in `ok` (besides 0) also count as success, e.g. 1 for `diff --no-index`.
pub(crate) fn git(dir: &Path, args: &[&str], ok: &[i32]) -> Result<String, CoreError> {
    run(dir, args, ok, None, &[]).map_err(|stderr| CoreError::Git { msg: stderr })
}

/// A write: `stdin` is piped in (e.g. a commit message). If another process (an agent, a terminal)
/// holds `index.lock`, waits 50, 150, 400 ms before giving up with `CoreError::Locked`.
/// The lock file is never removed: it belongs to whoever is writing.
pub(crate) fn git_write(dir: &Path, args: &[&str], stdin: Option<&str>) -> Result<String, CoreError> {
    git_write_env(dir, args, stdin, &[])
}

/// `git_write` with extra environment variables (e.g. GIT_INDEX_FILE).
/// Runs with the login shell's PATH, where hooks, git-lfs and gpg are found.
pub(crate) fn git_write_env(dir: &Path, args: &[&str], stdin: Option<&str>, env: &[(&str, &OsStr)]) -> Result<String, CoreError> {
    let env = [&[("PATH", OsStr::new(user_path()))], env].concat();
    let mut delays = [50, 150, 400].into_iter();
    loop {
        match run(dir, args, &[], stdin, &env) {
            Ok(out) => return Ok(out),
            Err(stderr) if stderr.contains(".lock': File exists") => match delays.next() {
                Some(ms) => sleep(Duration::from_millis(ms)),
                None => return Err(CoreError::Locked { msg: stderr }),
            },
            Err(stderr) => return Err(CoreError::Git { msg: stderr }),
        }
    }
}

/// `git_write` for what may take long, a push or a commit's hooks. Returns stdout, then stderr.
pub(crate) fn git_until(dir: &Path, args: &[&str], stdin: &str, stop: &StopSignal) -> Result<(String, String), CoreError> {
    let mut cmd = command(dir, args);
    match process::run(cmd.env("PATH", user_path()), stdin, None, stop) {
        Ok(Ended::Done(out)) => {
            if !out.status.success() {
                return Err(CoreError::Git { msg: failure(args, &out) });
            }
            Ok((String::from_utf8_lossy(&out.stdout).into_owned(), String::from_utf8_lossy(&out.stderr).trim().to_string()))
        }
        Ok(_) => Err(process::stopped()),
        Err(e) => Err(CoreError::Git { msg: format!("failed to run git: {e}") }),
    }
}

fn command(dir: &Path, args: &[&str]) -> Command {
    let mut cmd = Command::new("git");
    cmd.args(["-c", "core.quotepath=false", "-c", "color.ui=false"])
        .args(args)
        .current_dir(dir)
        .env("LC_ALL", "C") // stable, parseable messages
        .env("GIT_OPTIONAL_LOCKS", "0") // reads never take index.lock while an agent is working
        .env("GIT_TERMINAL_PROMPT", "0") // a GUI has no terminal: fail instead of hanging on a prompt
        .env("GIT_EDITOR", "true"); // never open an editor (rebase/merge --continue keep their messages)
    // File names with * ? [ : are names, not patterns. Not for a commit, whose hooks would inherit it: one that
    // looks for its files with `git diff --cached -- '*.ts'` would find none and let everything pass.
    let names_files = args.iter().skip_while(|a| **a != "--").nth(1).is_some() || args.iter().any(|a| a.starts_with("--pathspec-from-file"));
    if names_files && args[0] != "commit" {
        cmd.env("GIT_LITERAL_PATHSPECS", "1");
    }
    cmd
}

fn run(dir: &Path, args: &[&str], ok: &[i32], stdin: Option<&str>, env: &[(&str, &OsStr)]) -> Result<String, String> {
    let mut child = command(dir, args)
        .envs(env.iter().copied())
        .stdin(if stdin.is_some() { Stdio::piped() } else { Stdio::null() })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("failed to run git: {e}"))?;
    if let (Some(input), Some(mut pipe)) = (stdin, child.stdin.take()) {
        // A hook can end git before it reads this; what git says then matters more than the closed pipe.
        if let Err(e) = pipe.write_all(input.as_bytes()) && e.kind() != ErrorKind::BrokenPipe {
            return Err(format!("failed to write to git: {e}"));
        }
    }
    let out = child.wait_with_output().map_err(|e| format!("failed to run git: {e}"))?;
    let code = out.status.code().unwrap_or(-1);
    if code == 0 || ok.contains(&code) {
        Ok(String::from_utf8_lossy(&out.stdout).into_owned())
    } else {
        Err(failure(args, &out))
    }
}

/// What a failed git said. It reports conflicts, and that there is nothing to commit, on stdout.
fn failure(args: &[&str], out: &Output) -> String {
    let (said, err) = (String::from_utf8_lossy(&out.stdout), String::from_utf8_lossy(&out.stderr));
    let (said, err) = (said.trim(), err.trim());
    let conflicts: Vec<_> = said.lines().filter(|l| l.starts_with("CONFLICT (")).collect();
    match (err.is_empty(), said.is_empty()) {
        // Never an empty message: it would be an empty alert. The status also names a signal that ended git.
        (true, true) => format!("git {} failed without a message ({})", args.first().unwrap_or(&""), out.status),
        (true, false) => said.to_string(),
        _ => [&[err], conflicts.as_slice()].concat().join("\n"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    #[test]
    fn write_waits_for_a_foreign_index_lock_then_gives_up() {
        let dir = std::env::temp_dir().join(format!("otto-lock-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        git(&dir, &["init", "-q"], &[]).unwrap();
        fs::write(dir.join("a"), "a").unwrap();
        let lock = dir.join(".git/index.lock");

        // Lock released while we retry: succeeds.
        fs::write(&lock, "").unwrap();
        let releaser = {
            let lock = lock.clone();
            std::thread::spawn(move || {
                sleep(Duration::from_millis(100));
                fs::remove_file(lock).unwrap();
            })
        };
        git_write(&dir, &["add", "a"], None).unwrap();
        releaser.join().unwrap();

        // Lock held throughout: Locked, and the lock file is left alone.
        fs::write(&lock, "").unwrap();
        assert!(matches!(git_write(&dir, &["add", "a"], None), Err(CoreError::Locked { .. })));
        assert!(lock.exists());

        // git can fail without a word.
        let silent = git(&dir, &["rev-parse", "-q", "--verify", "nothing"], &[]).unwrap_err().to_string();
        assert!(silent.contains("git rev-parse") && silent.contains('1'), "{silent}");

        // One that ends without reading its stdin is judged by what it says.
        let unread = git_write(&dir, &["rev-parse", "--verify", "nothing"], Some(&"x".repeat(1 << 20))).unwrap_err().to_string();
        assert!(unread.contains("fatal"), "{unread}");

        // stdin reaches git.
        fs::remove_file(&lock).unwrap();
        assert_eq!(git_write(&dir, &["hash-object", "--stdin"], Some("hi\n")).unwrap().trim().len(), 40);
        fs::remove_dir_all(&dir).unwrap();
    }
}
