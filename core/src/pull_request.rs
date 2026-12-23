//! Opens a pull request on GitHub and writes review comments on it, through the user's own `gh`: its
//! login is used and Otto never sees a token. Everything up to the push is put back when a step fails.

use std::{
    io::Write,
    path::{Path, PathBuf},
    process::{Command, Stdio},
};

use serde_json::{Value, json};

use crate::{
    CoreError, RepoHandle, ai,
    branches::remotes,
    checkpoint::{branch as head_ref, snapshot},
    diff::{FileDiff, LineKind},
    history::{changes_between, file_diff_between},
    ops::{git, git_write},
    review::{ReviewComment, Severity, place},
    rewrite::index_tree,
};

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullRequest {
    pub number: u32,
    pub url: String,
    /// The branch it goes to.
    pub base: String,
    /// The commit that was pushed.
    pub head: String,
}

/// What the app needs to ask where a pull request goes.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullRequestSetup {
    /// "owner/name" on github.com.
    pub repository: String,
    /// The checked-out branch; None when HEAD is detached.
    pub branch: Option<String>,
    /// Branches on the remote, as of the last fetch.
    pub bases: Vec<String>,
    pub default_base: String,
    /// The open pull request of the checked-out branch.
    pub existing: Option<PullRequest>,
    /// The repository's pull request template, or empty.
    pub template: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum PullRequestPlace {
    /// The checked-out branch.
    Current,
    /// A new branch, which starts at the pull request's base or, without `from_base`, at HEAD.
    NewBranch { name: String, from_base: bool },
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullRequestDraft {
    pub place: PullRequestPlace,
    /// Branch on the remote, without the remote's name.
    pub base: String,
    /// Also the message of the commit made of `paths`.
    pub title: String,
    pub body: String,
    /// Changed files to commit first, as they are in the working tree.
    pub paths: Vec<String>,
    /// A commit to bring to the new branch.
    pub pick: Option<String>,
}

struct Gh {
    bin: PathBuf,
    dir: PathBuf,
}

impl Gh {
    fn find(dir: &Path) -> Result<Self, CoreError> {
        let bin = ai::find("gh").ok_or_else(|| {
            CoreError::coded("gh_missing", &[], "Pull requests need the GitHub CLI. Install `gh`, run `gh auth login`, then try again.")
        })?;
        Ok(Self { bin, dir: dir.to_path_buf() })
    }

    fn run(&self, args: &[&str], stdin: &str) -> Result<String, CoreError> {
        let failed = |e: std::io::Error| CoreError::Git { msg: format!("gh: {e}") };
        let mut child = Command::new(&self.bin)
            .args(args)
            .current_dir(&self.dir)
            .env("PATH", ai::user_path())
            .env("GH_PROMPT_DISABLED", "1")
            .env("GH_NO_UPDATE_NOTIFIER", "1")
            .env("NO_COLOR", "1")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(failed)?;
        // It may stop without reading; what it says then matters more than the closed pipe.
        let _ = child.stdin.take().unwrap().write_all(stdin.as_bytes());
        let out = child.wait_with_output().map_err(failed)?;
        if out.status.success() {
            return Ok(String::from_utf8_lossy(&out.stdout).into_owned());
        }
        // `gh api` prints GitHub's reasons on stdout.
        let (err, more) = (String::from_utf8_lossy(&out.stderr), String::from_utf8_lossy(&out.stdout));
        Err(CoreError::Git { msg: format!("{}\n{}", err.trim(), more.trim()).trim().to_string() })
    }

    fn signed_in(&self) -> Result<(), CoreError> {
        self.run(&["auth", "status", "--hostname", "github.com"], "")
            .map(drop)
            .map_err(|_| CoreError::coded("gh_signed_out", &[], "The GitHub CLI is not signed in. Run `gh auth login` in a terminal, then try again."))
    }

    fn open_for(&self, repository: &str, branch: &str, head: &str) -> Result<Option<PullRequest>, CoreError> {
        let args = ["pr", "list", "-R", repository, "--head", branch, "--state", "open", "--json", "number,url,baseRefName,isCrossRepository"];
        let list: Value = serde_json::from_str(&self.run(&args, "")?).map_err(CoreError::git)?;
        // A fork may have a branch of the same name.
        Ok(list.as_array().into_iter().flatten().find(|p| p["isCrossRepository"] != true).and_then(|p| {
            Some(PullRequest {
                number: p["number"].as_u64()? as u32,
                url: p["url"].as_str()?.into(),
                base: p["baseRefName"].as_str()?.into(),
                head: head.into(),
            })
        }))
    }
}

/// "owner/name" of an address on github.com, also through an SSH alias such as "github.com-work".
fn repository(url: &str) -> Option<String> {
    let rest = url.split_once("://").map_or(url, |(_, r)| r);
    let rest = rest.split_once('@').map_or(rest, |(_, r)| r);
    let (host, path) = rest.split_once([':', '/'])?;
    if host != "github.com" && host != "ssh.github.com" && !host.starts_with("github.com-") {
        return None;
    }
    let path = path.trim_start_matches("443/").trim_matches('/');
    let (owner, name) = path.strip_suffix(".git").unwrap_or(path).split_once('/')?;
    (!owner.is_empty() && !name.is_empty() && !name.contains('/')).then(|| format!("{owner}/{name}"))
}

/// The remote pull requests go to ("origin", or the only one) and its repository on GitHub.
fn github(dir: &Path) -> Result<(String, String), CoreError> {
    let all = remotes(dir)?;
    let remote = match &all[..] {
        [] => return Err(CoreError::coded("no_remote", &[], "This repository has no remote to push to")),
        [only] => only.clone(),
        _ => "origin".to_string(),
    };
    let url = git(dir, &["config", "--get", &format!("remote.{remote}.url")], &[1])?;
    let found = repository(url.trim());
    found.map(|r| (remote.clone(), r)).ok_or_else(|| {
        CoreError::coded("not_github", &[&remote], format!("{remote} is not on github.com. Otto opens pull requests on GitHub only."))
    })
}

fn template(dir: &Path) -> String {
    let named = |folder: &str| {
        let files = std::fs::read_dir(dir.join(folder)).ok()?;
        files.flatten().map(|f| f.path()).find(|p| p.file_name().is_some_and(|n| n.eq_ignore_ascii_case("pull_request_template.md")))
    };
    [".github", ".", "docs"].into_iter().find_map(named).and_then(|p| std::fs::read_to_string(p).ok()).unwrap_or_default()
}

fn head(dir: &Path) -> Result<String, CoreError> {
    Ok(git(dir, &["rev-parse", "HEAD"], &[])?.trim().to_string())
}

fn fetch(dir: &Path, remote: &str, base: &str) -> Result<(), CoreError> {
    git_write(dir, &["fetch", remote, &format!("+refs/heads/{base}:refs/remotes/{remote}/{base}")], None).map(drop)
}

/// The way back to before the pull request was started.
struct Start {
    /// Arguments of `git switch` for where HEAD was.
    head: Vec<String>,
    index: String,
}

impl Start {
    fn restore(&self, dir: &Path, new: Option<&str>, commit_on: Option<&str>) -> Result<(), CoreError> {
        // The commit's files go back to being changes before HEAD goes back, so they come along.
        if let Some(id) = commit_on {
            git_write(dir, &["reset", "-q", "--soft", id], None)?;
        }
        if let Some(name) = new {
            let mut args = vec!["switch", "-q"];
            args.extend(self.head.iter().map(String::as_str));
            git_write(dir, &args, None)?;
            git_write(dir, &["branch", "-D", name], None)?;
        }
        git_write(dir, &["read-tree", &self.index], None).map(drop)
    }
}

/// Branch, commit and push for `draft`. Returns the branch it pushed.
fn publish(dir: &Path, git_dir: &Path, remote: &str, draft: &PullRequestDraft) -> Result<String, CoreError> {
    let current = head_ref(dir)?.strip_prefix("refs/heads/").map(String::from);
    let new = match &draft.place {
        PullRequestPlace::NewBranch { name, .. } => Some(name.as_str()),
        PullRequestPlace::Current => None,
    };
    let branch = match new.map(String::from).or_else(|| current.clone()) {
        Some(b) => b,
        None => return Err(CoreError::coded("pr_detached", &[], "No branch is checked out. Choose a new branch for the pull request.")),
    };
    if branch == draft.base {
        let msg = format!("A pull request can't go from {branch} to itself. Choose a new branch, or another base.");
        return Err(CoreError::coded("pr_same_branch", &[&branch], msg));
    }
    fetch(dir, remote, &draft.base)?;
    let base = format!("{remote}/{}", draft.base);
    let index = index_tree(dir)?;
    if !draft.paths.is_empty() || new.is_some() {
        snapshot(dir, git_dir, "Before opening a pull request")?;
    }
    let start = Start { head: current.map_or_else(|| head(dir).map(|id| vec!["--detach".into(), id]), |b| Ok(vec![b]))?, index };

    if let PullRequestPlace::NewBranch { name, from_base } = &draft.place {
        // Changes come along; git refuses when they touch files that differ there.
        git_write(dir, &["switch", "-q", "--no-track", "-c", name, if *from_base { &base } else { "HEAD" }], None)?;
    }
    let mut commit_on = None;
    let done = (|| {
        if let Some(id) = &draft.pick {
            git_write(dir, &["cherry-pick", id], None).inspect_err(|_| drop(git_write(dir, &["cherry-pick", "--abort"], None)))?;
        }
        if !draft.paths.is_empty() {
            let mut add = vec!["add", "-A", "--"];
            let mut commit = vec!["commit", "-q", "-F", "-", "--only", "--"];
            add.extend(draft.paths.iter().map(String::as_str));
            commit.extend(draft.paths.iter().map(String::as_str));
            git_write(dir, &add, None)?;
            let before = head(dir)?;
            git_write(dir, &commit, Some(&draft.title))?;
            commit_on = Some(before);
        }
        if git(dir, &["rev-list", "--count", &format!("{base}..HEAD")], &[])?.trim() == "0" {
            let msg = format!("{branch} has no commits that {} doesn't have", draft.base);
            return Err(CoreError::coded("pr_empty", &[&branch, &draft.base], msg));
        }
        // Never forced: a branch of the same name that has other commits stays as it is.
        git_write(dir, &["push", "-u", remote, &format!("HEAD:refs/heads/{branch}")], None)
    })();
    if let Err(e) = done {
        return Err(match start.restore(dir, new, commit_on.as_deref()) {
            Ok(()) => e,
            Err(back) => CoreError::Git {
                msg: format!("{e}\n\nPutting things back failed too: {back}\nYour files are in the checkpoint “Before opening a pull request”."),
            },
        });
    }
    Ok(branch)
}

fn open(repo: &RepoHandle, gh: &Gh, draft: &PullRequestDraft) -> Result<PullRequest, CoreError> {
    if draft.title.trim().is_empty() {
        return Err(CoreError::coded("pr_untitled", &[], "Give the pull request a title"));
    }
    let dir = repo.workdir_path()?;
    let (remote, repository) = github(&dir)?;
    gh.signed_in()?; // before anything changes
    let mut branch = String::new();
    repo.mutate("Push for Pull Request", |dir| {
        branch = publish(dir, &repo.git_dir_path(), &remote, draft)?;
        Ok(vec![]) // it is on the remote, see push()
    })?;
    let pushed = head(&dir)?;
    let opened = (|| {
        if let Some(there) = gh.open_for(&repository, &branch, &pushed)? {
            return Ok(there);
        }
        let args = ["pr", "create", "-R", &repository, "--base", &draft.base, "--head", &branch, "--title", draft.title.trim(), "--body-file", "-"];
        let out = gh.run(&args, &draft.body)?;
        let url = out.lines().rev().map(str::trim).find(|l| l.starts_with("https://")).unwrap_or("").to_string();
        let number = url.rsplit('/').next().and_then(|n| n.parse().ok()).ok_or_else(|| CoreError::Git { msg: out.clone() })?;
        Ok(PullRequest { number, url, base: draft.base.clone(), head: pushed.clone() })
    })();
    opened.map_err(|e: CoreError| {
        let e = e.to_string();
        CoreError::coded("pr_not_opened", &[&branch, &e], format!("{branch} was pushed, but the pull request was not opened: {e}"))
    })
}

/// Keeps "@name" from notifying whoever has that name on GitHub. In `code` GitHub leaves it alone.
fn quiet(text: &str) -> String {
    text.split('`').enumerate().map(|(i, part)| if i % 2 == 0 { part.replace('@', "@\u{200b}") } else { part.to_string() }).collect::<Vec<_>>().join("`")
}

/// A code block, with a fence longer than any in the code.
fn fenced(kind: &str, code: &str) -> String {
    let longest = code.split(|c| c != '`').map(str::len).max().unwrap_or(0);
    let fence = "`".repeat(longest.max(2) + 1);
    format!("{fence}{kind}\n{code}\n{fence}")
}

const NAME: &str = "🐙 **Otto Agent**";

fn text(c: &ReviewComment, suggestion: Option<&str>) -> String {
    let severity = match c.severity {
        Severity::High => "High",
        Severity::Medium => "Medium",
        Severity::Low => "Low",
    };
    let mut out = format!("{NAME} · {severity}\n\n**{}**", quiet(&c.title));
    if !c.body.is_empty() {
        out.push_str(&format!("\n\n{}", quiet(&c.body)));
    }
    if let Some(code) = &c.suggestion {
        out.push_str(&format!("\n\n{}", fenced(suggestion.unwrap_or(""), code)));
    }
    out
}

/// The comment as GitHub takes it, or None when its line isn't in the pull request.
fn inline(c: &ReviewComment, diff: &FileDiff) -> Option<Value> {
    let at = place(diff, c)?;
    let lines = &diff.hunks[at.hunk as usize].lines;
    let l = &lines[at.line as usize];
    let line = if c.removed { l.old_line? } else { l.new_line? };
    let side = if c.removed { "LEFT" } else { "RIGHT" };
    // GitHub replaces exactly the commented lines: they have to be the ones the agent saw.
    let count = c.original.as_ref().map_or(1, |o| o.split('\n').count() as u32);
    let start = (line + 1).saturating_sub(count);
    let now: Vec<&str> = lines
        .iter()
        .filter(|l| l.kind != LineKind::Removed && l.new_line.is_some_and(|n| (start..=line).contains(&n)))
        .map(|l| l.text.as_str())
        .collect();
    let applies = !c.removed && c.original.as_deref() == Some(&now.join("\n"));
    let mut out = json!({ "path": c.path, "line": line, "side": side, "body": text(c, applies.then_some("suggestion")) });
    if applies && start < line {
        out["start_line"] = start.into();
        out["start_side"] = side.into();
    }
    Some(out)
}

fn post(repo: &RepoHandle, gh: &Gh, pr: &PullRequest, comments: &[ReviewComment], agent: &str) -> Result<u32, CoreError> {
    let dir = repo.workdir_path()?;
    let (remote, repository) = github(&dir)?;
    fetch(&dir, &remote, &pr.base)?;
    let from = git(&dir, &["merge-base", &format!("{remote}/{}", pr.base), &pr.head], &[])?.trim().to_string();
    let files = changes_between(&dir, &from, &pr.head)?;
    let (mut on_lines, mut rest) = (Vec::new(), Vec::new());
    for c in comments {
        let diff = files.iter().find(|f| f.path == c.path).map(|f| file_diff_between(&dir, &from, &pr.head, f)).transpose()?;
        match diff.and_then(|d| inline(c, &d)) {
            Some(v) => on_lines.push(v),
            None => rest.push(c),
        }
    }
    let body = |rest: &[&ReviewComment]| {
        let mut out = format!("{NAME} reviewed this change with {agent}. Suggestions: {}.", comments.len());
        for c in rest {
            out.push_str(&format!("\n\n---\n`{}`, line {}\n\n{}", c.path, c.line, text(c, None)));
        }
        out
    };
    let send = |body: String, comments: &[Value]| {
        let review = json!({ "commit_id": pr.head, "event": "COMMENT", "body": body, "comments": comments });
        gh.run(&["api", "--hostname", "github.com", "--method", "POST", &format!("repos/{repository}/pulls/{}/reviews", pr.number), "--input", "-"], &review.to_string())
    };
    match send(body(&rest), &on_lines) {
        Ok(_) => Ok(rest.len() as u32),
        // GitHub refuses the whole review for one line it doesn't find: then all of it goes in the text.
        Err(e) if !on_lines.is_empty() && e.to_string().contains("HTTP 422") => {
            send(body(&comments.iter().collect::<Vec<_>>()), &[])?;
            Ok(comments.len() as u32)
        }
        Err(e) => Err(e),
    }
}

#[uniffi::export]
impl RepoHandle {
    /// Where a pull request can go. Fails when there is no GitHub remote, or `gh` isn't ready.
    pub fn pull_request_setup(&self) -> Result<PullRequestSetup, CoreError> {
        let dir = self.workdir_path()?;
        let (remote, repository) = github(&dir)?;
        let gh = Gh::find(&dir)?;
        gh.signed_in()?;
        let prefix = format!("refs/remotes/{remote}/");
        let refs = git(&dir, &["for-each-ref", "--format=%(refname)", &prefix], &[])?;
        let bases: Vec<String> = refs.lines().filter_map(|r| r.strip_prefix(&prefix)).filter(|b| *b != "HEAD").map(String::from).collect();
        let default_base = gh.run(&["repo", "view", &repository, "--json", "defaultBranchRef", "--jq", ".defaultBranchRef.name"], "")?.trim().to_string();
        let branch = head_ref(&dir)?.strip_prefix("refs/heads/").map(String::from);
        let existing = match &branch {
            Some(b) => gh.open_for(&repository, b, &head(&dir)?)?,
            None => None,
        };
        Ok(PullRequestSetup { repository, branch, bases, default_base, existing, template: template(&dir) })
    }

    /// Commits what the draft names, pushes the branch and opens its pull request, or returns the one
    /// that is already open. When a step before the push fails, branch, index and files are as before.
    pub fn open_pull_request(&self, draft: PullRequestDraft) -> Result<PullRequest, CoreError> {
        open(self, &Gh::find(&self.workdir_path()?)?, &draft)
    }

    /// Writes `comments` on the pull request as one review, signed Otto Agent. Returns how many are in
    /// the review's text because their line isn't part of the pull request.
    pub fn post_review(&self, pr: PullRequest, comments: Vec<ReviewComment>, agent: String) -> Result<u32, CoreError> {
        post(self, &Gh::find(&self.workdir_path()?)?, &pr, &comments, &agent)
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::{fs, os::unix::fs::PermissionsExt, sync::Arc};

    /// A repository on main with an "origin" that git reaches on disk and Otto takes for GitHub, and a
    /// `gh` that writes down what it is asked.
    struct World {
        dir: PathBuf,
        work: PathBuf,
        repo: Arc<RepoHandle>,
        gh: Gh,
    }

    impl World {
        fn new(name: &str) -> Self {
            let dir = std::env::temp_dir().join(format!("otto-pr-{name}-{}", std::process::id()));
            let _ = fs::remove_dir_all(&dir);
            let (work, remote) = (dir.join("work"), dir.join("remote.git"));
            fs::create_dir_all(&work).unwrap();
            git(&dir, &["init", "-q", "--bare", "-b", "main", remote.to_str().unwrap()], &[]).unwrap();
            let instead = format!("url.{}.insteadOf", remote.display());
            for args in [
                &["init", "-q", "-b", "main"][..],
                &["config", "user.name", "t"],
                &["config", "user.email", "t@t"],
                &["config", "commit.gpgsign", "false"],
                &["config", &instead, "https://github.com/you/shop.git"],
                &["remote", "add", "origin", "https://github.com/you/shop.git"],
            ] {
                git(&work, args, &[]).unwrap();
            }
            let bin = dir.join("gh");
            let script = r#"#!/bin/sh
d=$(dirname "$0")
echo "$*" >> "$d/calls"
case "$1 $2" in
  "auth status") [ ! -e "$d/signed-out" ] ;;
  "pr list") cat "$d/open" 2>/dev/null || echo '[]' ;;
  "pr create") cat > "$d/body"; [ -e "$d/no-create" ] && { echo 'no permission' >&2; exit 1; }; echo "https://github.com/you/shop/pull/7" ;;
  api*) n=$(ls "$d" | grep -c '^review'); cat > "$d/review$n"
     if [ -e "$d/picky" ] && ! grep -q '"comments":\[\]' "$d/review$n"; then echo 'gh: Unprocessable Entity (HTTP 422)' >&2; exit 1; fi ;;
esac
"#;
            fs::write(&bin, script).unwrap();
            fs::set_permissions(&bin, fs::Permissions::from_mode(0o755)).unwrap();
            let repo = RepoHandle::open(work.display().to_string()).unwrap();
            let gh = Gh { bin, dir: work.clone() };
            let w = Self { dir, work, repo, gh };
            w.write("a.txt", &(1..=9).map(|n| format!("line {n}\n")).collect::<String>());
            w.git(&["add", "-A"]);
            w.git(&["commit", "-q", "-m", "init"]);
            w.git(&["push", "-q", "-u", "origin", "main"]);
            w
        }

        fn git(&self, args: &[&str]) -> String {
            git(&self.work, args, &[]).unwrap().trim().to_string()
        }

        fn write(&self, file: &str, text: &str) {
            fs::write(self.work.join(file), text).unwrap();
        }

        fn draft(&self, place: PullRequestPlace, paths: &[&str]) -> PullRequestDraft {
            PullRequestDraft { place, base: "main".into(), title: "Better a".into(), body: "Why".into(), paths: paths.iter().map(|p| p.to_string()).collect(), pick: None }
        }

        fn review(&self, n: u32) -> Value {
            serde_json::from_str(&fs::read_to_string(self.dir.join(format!("review{n}"))).unwrap()).unwrap()
        }

        fn state(&self) -> [String; 4] {
            [self.git(&["symbolic-ref", "HEAD"]), self.git(&["status", "--porcelain"]), self.git(&["branch", "--list"]), self.git(&["rev-parse", "HEAD"])]
        }
    }

    impl Drop for World {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.dir);
        }
    }

    fn new(name: &str) -> PullRequestPlace {
        PullRequestPlace::NewBranch { name: name.into(), from_base: true }
    }

    fn comment(path: &str, line: u32, code: &str) -> ReviewComment {
        ReviewComment {
            path: path.into(), line, removed: false, code: code.into(), severity: Severity::High, title: "Ask @ada".into(),
            body: "Use `@Test`".into(), suggestion: None, original: None,
        }
    }

    #[test]
    fn repositories_on_github() {
        for (url, name) in [
            ("https://github.com/you/shop.git", Some("you/shop")),
            ("https://user@github.com/you/shop/", Some("you/shop")),
            ("git@github.com:you/shop.git", Some("you/shop")),
            ("git@github.com-work:you/shop", Some("you/shop")),
            ("ssh://git@ssh.github.com:443/you/shop.git", Some("you/shop")),
            ("https://gitlab.com/you/shop.git", None),
            ("https://github.com.example.org/you/shop.git", None),
            ("/Users/me/shop", None),
        ] {
            assert_eq!(repository(url).as_deref(), name, "{url}");
        }
    }

    #[test]
    fn uncommitted_files_go_to_a_new_branch_and_comments_to_their_lines() {
        let w = World::new("new");
        w.write("a.txt", "line 1\nline 2\nline 3\nline 4\nbetter 5\nline 6\nline 7\nline 8\nline 9\n");
        w.write("new.txt", "fresh\n");
        w.write("mine.txt", "not in the pull request\n");
        fs::remove_file(w.work.join("a.txt")).unwrap(); // and back, so that the index notices
        w.write("a.txt", "line 1\nline 2\nline 3\nline 4\nbetter 5\nline 6\nline 7\nline 8\nline 9\n");
        let pr = open(&w.repo, &w.gh, &w.draft(new("better"), &["a.txt", "new.txt"])).unwrap();
        assert_eq!((pr.number, pr.url.as_str()), (7, "https://github.com/you/shop/pull/7"));
        assert_eq!(w.git(&["status", "--porcelain"]), "?? mine.txt");
        assert_eq!(w.git(&["log", "-1", "--format=%s"]), "Better a");
        assert_eq!(w.git(&["rev-parse", "origin/better"]), pr.head);
        assert_eq!(w.git(&["rev-parse", "--abbrev-ref", "better@{u}"]), "origin/better");
        assert_eq!(fs::read_to_string(w.dir.join("body")).unwrap(), "Why");
        assert_eq!(w.repo.undo_label(), None, "it is on the remote");

        let mut fix = comment("a.txt", 5, "better 5");
        (fix.suggestion, fix.original) = (Some("4\n5".into()), Some("line 4\nbetter 5".into()));
        let gone = comment("a.txt", 5, "never there");
        assert_eq!(post(&w.repo, &w.gh, &pr, &[fix, comment("new.txt", 1, "fresh"), gone], "Claude").unwrap(), 1);
        let r = w.review(0);
        assert_eq!((r["commit_id"].as_str(), r["event"].as_str()), (Some(pr.head.as_str()), Some("COMMENT")));
        let c = &r["comments"][0];
        assert_eq!((&c["path"], &c["start_line"], &c["line"], &c["side"]), (&json!("a.txt"), &json!(4), &json!(5), &json!("RIGHT")));
        let text = c["body"].as_str().unwrap();
        assert!(text.starts_with("🐙 **Otto Agent** · High") && text.contains("```suggestion\n4\n5\n```"), "{text}");
        assert!(text.contains("Ask @\u{200b}ada") && text.contains("`@Test`"), "nobody is notified: {text}");
        assert_eq!((&r["comments"][1]["line"], &r["comments"][1]["start_line"]), (&json!(1), &Value::Null));
        assert_eq!(r["comments"].as_array().unwrap().len(), 2);
        assert!(r["body"].as_str().unwrap().contains("with Claude") && r["body"].as_str().unwrap().contains("`a.txt`, line 5"));
    }

    #[test]
    fn a_suggestion_for_lines_that_changed_since_is_only_shown() {
        let w = World::new("stale");
        w.write("a.txt", "line 1\nline 2\nline 3\nother 4\nbetter 5\nline 6\nline 7\nline 8\nline 9\n");
        let pr = open(&w.repo, &w.gh, &w.draft(new("stale"), &["a.txt"])).unwrap();
        let mut fix = comment("a.txt", 5, "better 5");
        (fix.suggestion, fix.original) = (Some("4\n5".into()), Some("line 4\nbetter 5".into()));
        post(&w.repo, &w.gh, &pr, &[fix], "Claude").unwrap();
        let c = &w.review(0)["comments"][0];
        assert_eq!(c["start_line"], Value::Null);
        assert!(!c["body"].as_str().unwrap().contains("suggestion") && c["body"].as_str().unwrap().contains("```\n4\n5\n```"));
    }

    #[test]
    fn a_failed_step_puts_everything_back() {
        let w = World::new("back");
        w.write("a.txt", "staged\n");
        w.git(&["add", "a.txt"]);
        w.write("a.txt", "staged\nand not\n");
        w.write("new.txt", "fresh\n");
        let before = w.state();
        let hook = w.work.join(".git/hooks/pre-push");
        fs::create_dir_all(hook.parent().unwrap()).unwrap();
        fs::write(&hook, "#!/bin/sh\necho 'tests fail' >&2; exit 1\n").unwrap();
        fs::set_permissions(&hook, fs::Permissions::from_mode(0o755)).unwrap();
        let e = open(&w.repo, &w.gh, &w.draft(new("better"), &["a.txt", "new.txt"])).unwrap_err().to_string();
        assert!(e.contains("tests fail"), "{e}");
        assert_eq!(w.state(), before);
        assert_eq!(w.git(&["show", ":a.txt"]), "staged");
        assert_eq!(fs::read_to_string(w.work.join("a.txt")).unwrap(), "staged\nand not\n");

        // The same on the branch that is checked out.
        w.git(&["switch", "-q", "-c", "here"]);
        let before = w.state();
        assert!(open(&w.repo, &w.gh, &w.draft(PullRequestPlace::Current, &["a.txt"])).is_err());
        assert_eq!(w.state(), before);
        assert!(!fs::read_to_string(w.dir.join("calls")).unwrap().contains("pr create"));

        // Without a login nothing is even tried.
        fs::write(w.dir.join("signed-out"), "").unwrap();
        assert!(open(&w.repo, &w.gh, &w.draft(new("x"), &["a.txt"])).unwrap_err().to_string().contains("not signed in"));
        assert_eq!(w.state(), before);
    }

    #[test]
    fn the_branch_can_be_the_current_one_and_its_pull_request_open_already() {
        let w = World::new("current");
        let same = open(&w.repo, &w.gh, &w.draft(PullRequestPlace::Current, &[])).unwrap_err().to_string();
        assert!(same.contains("from main to itself"), "{same}");
        w.git(&["switch", "-q", "-c", "work"]);
        let empty = open(&w.repo, &w.gh, &w.draft(PullRequestPlace::Current, &[])).unwrap_err().to_string();
        assert!(empty.contains("no commits"), "{empty}");
        fs::remove_file(w.work.join("a.txt")).unwrap();
        w.write("b.txt", "b\n");
        fs::write(w.dir.join("no-create"), "").unwrap();
        let e = open(&w.repo, &w.gh, &w.draft(PullRequestPlace::Current, &["a.txt", "b.txt"])).unwrap_err().to_string();
        assert!(e.contains("work was pushed") && e.contains("no permission"), "{e}");
        assert_eq!(w.git(&["status", "--porcelain"]), "", "the deleted file is committed too");

        // Trying again needs nothing new to commit. A fork's branch of the same name is not ours.
        fs::write(w.dir.join("open"), r#"[{"number":3,"url":"u3","baseRefName":"main","isCrossRepository":true},{"number":4,"url":"u4","baseRefName":"main","isCrossRepository":false}]"#).unwrap();
        assert_eq!(open(&w.repo, &w.gh, &w.draft(PullRequestPlace::Current, &[])).unwrap().number, 4);
    }

    #[test]
    fn the_template_is_found_whatever_its_case() {
        let w = World::new("template");
        assert_eq!(template(&w.work), "");
        fs::create_dir_all(w.work.join(".github")).unwrap();
        w.write(".github/PULL_REQUEST_TEMPLATE.md", "## Why\n");
        assert_eq!(template(&w.work), "## Why\n");
    }

    #[test]
    fn a_commit_is_brought_to_a_new_branch() {
        let w = World::new("pick");
        w.write("b.txt", "b\n");
        w.git(&["add", "-A"]);
        w.git(&["commit", "-q", "-m", "not for the pull request"]);
        w.write("c.txt", "c\n");
        w.git(&["add", "-A"]);
        w.git(&["commit", "-q", "-m", "wanted"]);
        let mut draft = w.draft(new("picked"), &[]);
        draft.pick = Some(w.git(&["rev-parse", "HEAD"]));
        open(&w.repo, &w.gh, &draft).unwrap();
        assert_eq!(w.git(&["log", "--format=%s", "origin/main..origin/picked"]), "wanted");

        // One that doesn't apply there leaves nothing behind.
        w.git(&["switch", "-q", "main"]);
        w.write("b.txt", "b\nb2\n");
        w.git(&["commit", "-q", "-am", "needs the first"]);
        let before = w.state();
        let mut draft = w.draft(new("conflict"), &[]);
        draft.pick = Some(w.git(&["rev-parse", "HEAD"]));
        assert!(open(&w.repo, &w.gh, &draft).is_err());
        assert_eq!(w.state(), before);
    }

    #[test]
    fn when_github_refuses_a_line_all_comments_go_in_the_text() {
        let w = World::new("refused");
        w.write("b.txt", "b\n");
        let pr = open(&w.repo, &w.gh, &w.draft(new("b"), &["b.txt"])).unwrap();
        fs::write(w.dir.join("picky"), "").unwrap();
        assert_eq!(post(&w.repo, &w.gh, &pr, &[comment("b.txt", 1, "b")], "Codex").unwrap(), 1);
        assert!(w.review(1)["body"].as_str().unwrap().contains("Ask @"));
    }
}
