//! Brings changes to a branch, pushes it, opens its pull request and writes review comments there.
//! Everything up to the push is put back when a step fails or the user stops it.

use std::{path::Path, sync::Arc};

use crate::{
    CoreError, RepoHandle, ai,
    branches::delete_on_remote,
    checkpoint::{branch as head_ref, snapshot},
    diff::{FileDiff, LineKind},
    discussion::{OnSite, answer},
    forge::{Forge, Note, Site, Spot, Tools},
    history::{changes_between, file_diff_between},
    ops::{git, git_until, git_write},
    process::{StopSignal, is_stopped},
    review::{ReviewComment, Severity, place},
    rewrite::index_tree,
};

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullRequest {
    pub number: u32,
    pub url: String,
    /// The branch it goes to.
    pub base: String,
    pub branch: String,
    /// The commit that was pushed.
    pub head: String,
    pub title: String,
    /// Who opened it, by their name on the site.
    pub author: String,
}

/// What the app needs to ask where a pull request goes.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullRequestSetup {
    /// The remote it goes to, "origin" mostly, and the repository there.
    pub remote: String,
    pub repository: String,
    pub forge: Forge,
    /// Otto can open it and post comments. Without, it pushes and the site's page does the rest.
    pub ready: bool,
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
    /// Names Otto Agent as co-author of the commit made of `paths`.
    pub signed: bool,
    /// Opens it as a draft: nobody is asked for a review yet.
    pub unfinished: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum PullRequestOutcome {
    Open { pull_request: PullRequest },
    /// Pushed; the pull request is opened on this page, if the site has one that is known.
    OnPage { branch: String, url: Option<String> },
    /// Stopped by the user when the branch was already pushed. `created`: the remote didn't have it before.
    Stopped { remote: String, branch: String, head: String, created: bool },
}

/// The repository's own template. It goes to agents and into the pull request, so not from just anywhere.
pub(crate) fn template(dir: &Path) -> String {
    let rules = ai::ottoignore(dir);
    let named = |folder: &str| {
        let files = std::fs::read_dir(dir.join(folder)).ok()?;
        files.flatten().map(|f| f.file_name()).find(|n| n.eq_ignore_ascii_case("pull_request_template.md")).map(|n| Path::new(folder).join(n))
    };
    [".github", ".", "docs"].into_iter().find_map(named).and_then(|p| ai::repo_text(dir, &p, &rules)).unwrap_or_default()
}

pub(crate) fn head(dir: &Path) -> Result<String, CoreError> {
    Ok(git(dir, &["rev-parse", "HEAD"], &[])?.trim().to_string())
}

pub(crate) fn fetch(dir: &Path, remote: &str, base: &str, stop: &StopSignal) -> Result<(), CoreError> {
    git_until(dir, &["fetch", remote, &format!("+refs/heads/{base}:refs/remotes/{remote}/{base}")], "", stop).map(drop)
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

struct Pushed {
    branch: String,
    head: String,
    /// The remote didn't have the branch before.
    created: bool,
    /// What the remote said.
    said: String,
}

/// Branch, commit and push for `draft`.
fn publish(dir: &Path, git_dir: &Path, remote: &str, draft: &PullRequestDraft, stop: &StopSignal) -> Result<Pushed, CoreError> {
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
    fetch(dir, remote, &draft.base, stop)?;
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
    let created = git(dir, &["rev-parse", "-q", "--verify", &format!("refs/remotes/{remote}/{branch}")], &[1])?.is_empty();
    let mut commit_on = None;
    let done = (|| {
        stop.check()?;
        if let Some(id) = &draft.pick {
            git_write(dir, &["cherry-pick", id], None).inspect_err(|_| drop(git_write(dir, &["cherry-pick", "--abort"], None)))?;
        }
        if !draft.paths.is_empty() {
            let mut add = vec!["add", "-A", "--"];
            let mut commit = vec!["commit", "-q", "-F", "-", "--only", "--"];
            add.extend(draft.paths.iter().map(String::as_str));
            let literal: Vec<_> = draft.paths.iter().map(|p| format!(":(literal){p}")).collect(); // see `ops::command`
            commit.extend(literal.iter().map(String::as_str));
            git_write(dir, &add, None)?;
            commit_on = Some(head(dir)?); // before it: it may be stopped just after the commit is made
            let message = if draft.signed { format!("{}\n\n{CO_AUTHOR}", draft.title.trim()) } else { draft.title.clone() };
            git_until(dir, &commit, &message, stop)?;
        }
        if git(dir, &["rev-list", "--count", &format!("{base}..HEAD")], &[])?.trim() == "0" {
            let msg = format!("{branch} has no commits that {} doesn't have", draft.base);
            return Err(CoreError::coded("pr_empty", &[&branch, &draft.base], msg));
        }
        let head = head(dir)?;
        let to = format!("refs/heads/{branch}");
        // Never forced: a branch of the same name that has other commits stays as it is.
        let said = match git_until(dir, &["push", "-u", remote, &format!("HEAD:{to}")], "", stop) {
            Ok((_, said)) => said,
            // Stopped too late to keep it from arriving?
            Err(e) if is_stopped(&e) => match git_until(dir, &["ls-remote", remote, &to], "", &StopSignal::new()) {
                Ok((there, _)) if there.starts_with(&head) => String::new(),
                Ok(_) => return Err(e),
                Err(_) => {
                    let msg = format!("Stopped, and everything here is as before. {remote} can't be reached, so check there whether {branch} arrived.");
                    return Err(CoreError::coded("pr_unsure", &[remote, &branch], msg));
                }
            },
            Err(e) => return Err(e),
        };
        Ok((head, said))
    })();
    let e = match done {
        Ok((head, said)) => return Ok(Pushed { branch, head, created, said }),
        Err(e) => e,
    };
    Err(match start.restore(dir, new, commit_on.as_deref()) {
        Ok(()) => e,
        Err(back) => CoreError::Git {
            msg: format!("{e}\n\nPutting things back failed too: {back}\nYour files are in the checkpoint “Before opening a pull request”."),
        },
    })
}

fn open(repo: &RepoHandle, tools: &Tools, draft: &PullRequestDraft, stop: &StopSignal) -> Result<PullRequestOutcome, CoreError> {
    // More commits for a branch that has a pull request need none.
    if draft.title.trim().is_empty() && (draft.place != PullRequestPlace::Current || !draft.paths.is_empty()) {
        return Err(CoreError::coded("pr_untitled", &[], "Give the pull request a title"));
    }
    let site = Site::of(&repo.workdir_path()?, tools)?;
    let mut pushed = None;
    repo.mutate("Push for Pull Request", |dir| {
        pushed = Some(publish(dir, &repo.git_dir_path(), &site.remote, draft, stop)?);
        Ok(vec![]) // it is on the remote, see push()
    })?;
    let Pushed { branch, head, created, said } = pushed.unwrap();
    let title = Some(draft.title.trim()).filter(|t| !t.is_empty()).unwrap_or(&branch);
    let title = &site.titled(title, draft.unfinished);
    if stop.stopped() {
        return Ok(PullRequestOutcome::Stopped { remote: site.remote, branch, head, created });
    }
    if !site.ready() {
        let url = site.page(&branch, &draft.base, title, &draft.body, &said);
        return Ok(PullRequestOutcome::OnPage { branch, url });
    }
    let opened = match site.open_for(&branch, &head) {
        Ok(None) => site.create(&branch, &draft.base, &head, title, &draft.body, draft.unfinished),
        Ok(Some(there)) => Ok(there),
        Err(e) => Err(e),
    };
    opened.map(|pull_request| PullRequestOutcome::Open { pull_request }).map_err(|e| {
        let e = e.to_string();
        // GitHub has them only in some plans' private repositories.
        if draft.unfinished && e.to_lowercase().contains("draft pull requests are not supported") {
            let msg = format!("{branch} was pushed, but this repository doesn't allow draft pull requests. Turn off Open as Draft and try again.");
            return CoreError::coded("pr_no_drafts", &[&branch], msg);
        }
        CoreError::coded("pr_not_opened", &[&branch, &e], format!("{branch} was pushed, but the pull request was not opened: {e}"))
    })
}

/// Keeps "@name" from notifying whoever has that name on the site. In `code` it is left alone.
fn quiet(text: &str) -> String {
    text.split('`').enumerate().map(|(i, part)| if i % 2 == 0 { part.replace('@', "@\u{200b}") } else { part.to_string() }).collect::<Vec<_>>().join("`")
}

const NAME: &str = "🐙 **Otto Agent**";
const CO_AUTHOR: &str = "Co-authored-by: Otto Agent <agent@ottogui.app>";

fn words(c: &ReviewComment, signed: bool) -> String {
    let severity = match c.severity {
        Severity::High => "High",
        Severity::Medium => "Medium",
        Severity::Low => "Low",
    };
    let mut out = if signed { format!("{NAME} · {severity}\n\n") } else { String::new() };
    out.push_str(&format!("**{}**", quiet(&c.title)));
    if !c.body.is_empty() {
        out.push_str(&format!("\n\n{}", quiet(&c.body)));
    }
    out
}

/// Where the comment goes in the pull request, or None when its line isn't there.
fn spot(c: &ReviewComment, diff: &FileDiff) -> Option<Spot> {
    let at = place(diff, c)?;
    let lines = &diff.hunks[at.hunk as usize].lines;
    let l = &lines[at.line as usize];
    let line = if c.removed { l.old_line? } else { l.new_line? };
    // The site replaces exactly the commented lines: they have to be the ones the agent saw.
    let count = c.original.as_ref().map_or(1, |o| o.split('\n').count() as u32);
    let start = (line + 1).saturating_sub(count);
    let now: Vec<&str> = lines
        .iter()
        .filter(|l| l.kind != LineKind::Removed && l.new_line.is_some_and(|n| (start..=line).contains(&n)))
        .map(|l| l.text.as_str())
        .collect();
    let applies = !c.removed && c.original.as_deref() == Some(&now.join("\n"));
    Some(Spot { removed: c.removed, start: if applies { start } else { line }, line, applies })
}

/// What a review says besides its comments, and in whose name.
struct Cover<'a> {
    /// The user's own words, above everything else. May be empty.
    message: &'a str,
    agent: &'a str,
    signed: bool,
}

impl Cover<'_> {
    fn text(&self, count: usize, rest: &[&Note]) -> String {
        let mut out = vec![];
        if !self.message.trim().is_empty() {
            out.push(self.message.trim().to_string());
        }
        if self.signed {
            out.push(format!("{NAME} reviewed this change with {}. Suggestions: {count}.", self.agent));
        } else if out.is_empty() {
            out.push(format!("Suggestions: {count}."));
        }
        let mut out = out.join("\n\n");
        for n in rest {
            out.push_str(&format!("\n\n---\n`{}`, line {}\n\n{}", n.path, n.line, n.text(None)));
        }
        out
    }
}

/// `line` tells which line of the pull request a comment is on, given its own; None when it isn't there.
fn post(dir: &Path, site: &Site, pr: &PullRequest, comments: &[ReviewComment], cover: &Cover, stop: &StopSignal, mut line: impl FnMut(&ReviewComment) -> Result<Option<u32>, CoreError>) -> Result<u32, CoreError> {
    fetch(dir, &site.remote, &pr.base, stop)?;
    let from = git(dir, &["merge-base", &site.tracking(&pr.base), &pr.head], &[])?.trim().to_string();
    let files = changes_between(dir, &from, &pr.head)?;
    let mut notes = Vec::new();
    for c in comments {
        let file = files.iter().find(|f| f.path == c.path);
        let diff = file.map(|f| file_diff_between(dir, &from, &pr.head, f)).transpose()?;
        let there = line(c)?.map(|line| ReviewComment { line, ..c.clone() });
        notes.push(Note {
            path: c.path.clone(),
            old_path: file.and_then(|f| f.old_path.clone()),
            line: c.line,
            words: words(c, cover.signed),
            code: c.suggestion.clone(),
            spot: there.zip(diff).and_then(|(c, d)| spot(&c, &d)),
        });
    }
    stop.check()?;
    site.review(pr, &notes, |rest| cover.text(notes.len(), rest), stop)
}

/// Posts to a pull request as it is on the site, which may be behind or ahead of the branch here.
fn post_there(dir: &Path, site: &Site, pr: &PullRequest, base: &str, comments: &[ReviewComment], cover: &Cover, stop: &StopSignal) -> Result<u32, CoreError> {
    if comments.is_empty() {
        return answer(site, pr.number, None, cover.message).map(|()| 0);
    }
    let mut there = OnSite::read(dir, site, pr, base, stop)?;
    let pr = PullRequest { head: there.head.clone(), ..pr.clone() };
    post(dir, site, &pr, comments, cover, stop, |c| there.line_of(c))
}

/// Fetches both ends of a pull request. Returns what its changes are compared with.
fn compared_with(dir: &Path, site: &Site, pr: &PullRequest) -> Result<String, CoreError> {
    for branch in [&pr.base, &pr.branch] {
        fetch(dir, &site.remote, branch, &StopSignal::new())?;
    }
    Ok(format!("{}/{}", site.remote, pr.base))
}

fn setup(repo: &RepoHandle, tools: &Tools) -> Result<PullRequestSetup, CoreError> {
    let dir = repo.workdir_path()?;
    let site = Site::of(&dir, tools)?;
    let prefix = format!("refs/remotes/{}/", site.remote);
    let refs = git(&dir, &["for-each-ref", "--format=%(refname)", &prefix], &[])?;
    let bases: Vec<String> = refs.lines().filter_map(|r| r.strip_prefix(&prefix)).filter(|b| *b != "HEAD").map(String::from).collect();
    let branch = head_ref(&dir)?.strip_prefix("refs/heads/").map(String::from);
    let (default_base, existing) = if site.ready() {
        let existing = match &branch {
            Some(b) => site.open_for(b, &head(&dir)?)?,
            None => None,
        };
        (site.default_base()?, existing)
    } else {
        let set = git(&dir, &["symbolic-ref", "-q", &format!("{prefix}HEAD")], &[1])?;
        let set = set.trim().strip_prefix(&prefix).map(String::from);
        let usual = || ["main", "master"].into_iter().map(String::from).find(|b| bases.contains(b));
        (set.or_else(usual).or_else(|| bases.first().cloned()).unwrap_or_else(|| "main".into()), None)
    };
    let (ready, template) = (site.ready(), template(&dir));
    Ok(PullRequestSetup { remote: site.remote, repository: site.name, forge: site.forge, ready, branch, bases, default_base, existing, template })
}

#[uniffi::export]
impl RepoHandle {
    /// Where a pull request can go. Fails when there is no remote.
    pub fn pull_request_setup(&self) -> Result<PullRequestSetup, CoreError> {
        setup(self, &Tools::find())
    }

    /// Commits what the draft names, pushes the branch and opens its pull request, or returns the one
    /// that is already open. When a step before the push fails or `stop` comes before it, branch, index
    /// and files are as before.
    pub fn open_pull_request(&self, draft: PullRequestDraft, stop: Arc<StopSignal>) -> Result<PullRequestOutcome, CoreError> {
        open(self, &Tools::find(), &draft, &stop)
    }

    /// Writes `comments` on the pull request, headed Otto Agent or not (`signed` would be a C keyword). Returns how many are in the
    /// summary's text because their line isn't part of the pull request.
    pub fn post_review(&self, pr: PullRequest, comments: Vec<ReviewComment>, agent: String, as_agent: bool, stop: Arc<StopSignal>) -> Result<u32, CoreError> {
        let dir = self.workdir_path()?;
        let cover = Cover { message: "", agent: &agent, signed: as_agent };
        post(&dir, &Site::of(&dir, &Tools::find())?, &pr, &comments, &cover, &stop, |c| Ok(Some(c.line)))
    }

    /// Writes `comments` and the user's own `message` on a pull request that is already open, whoever opened it.
    /// Nothing is pushed. The comments are about the checked-out branch's changes since `base`. Returns how many
    /// are in the review's text because their line isn't part of the pull request on the site.
    #[allow(clippy::too_many_arguments)]
    pub fn review_pull_request(&self, pr: PullRequest, base: String, comments: Vec<ReviewComment>, message: String, agent: String, as_agent: bool, stop: Arc<StopSignal>) -> Result<u32, CoreError> {
        let dir = self.workdir_path()?;
        let cover = Cover { message: &message, agent: &agent, signed: as_agent };
        post_there(&dir, &Site::of(&dir, &Tools::find())?, &pr, &base, &comments, &cover, &stop)
    }

    /// Brings what the site has of the pull request and the branch it goes to, and names that one ("origin/main"),
    /// for `branch_files` and a review. The branch here stays where it is.
    pub fn pull_request_base(&self, pr: PullRequest) -> Result<String, CoreError> {
        let dir = self.workdir_path()?;
        compared_with(&dir, &Site::of(&dir, &Tools::find())?, &pr)
    }

    /// Closes the pull request without merging it. The site keeps it, with its comments.
    pub fn close_pull_request(&self, pr: PullRequest) -> Result<(), CoreError> {
        Site::of(&self.workdir_path()?, &Tools::find())?.close(pr.number)
    }

    /// Deletes a branch on the remote, unless it got other commits than `head`. The one here stays.
    pub fn delete_pushed_branch(&self, remote: String, branch: String, head: String) -> Result<(), CoreError> {
        self.mutate("Delete Pushed Branch", |dir| delete_on_remote(dir, &remote, &branch, &head).map(|()| vec![]))
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use crate::discussion::{self, LinePlace, ThreadLine, Verdict, place_threads};
    use serde_json::{Value, json};
    use std::{fs, os::unix::fs::PermissionsExt, path::{Path, PathBuf}, thread, time::Duration};

    /// A repository on main with an "origin" that git reaches on disk and Otto takes for GitHub or
    /// another site, and a `gh` and `glab` that write down what they are asked.
    struct World {
        dir: PathBuf,
        work: PathBuf,
        repo: Arc<RepoHandle>,
        tools: Tools,
    }

    impl World {
        fn new(name: &str) -> Self {
            Self::at(name, "https://github.com/you/shop.git")
        }

        fn at(name: &str, url: &str) -> Self {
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
                &["config", &instead, url],
                &["remote", "add", "origin", url],
            ] {
                git(&work, args, &[]).unwrap();
            }
            let gh = script(&dir.join("gh"), r#"
case "$1 $5 $6" in
  auth*) [ ! -e "$d/signed-out" ] ;;
  *"GET repos/you/shop/pulls"*) cat "$d/open" 2>/dev/null || echo '[]' ;;
  *"GET repos/you/shop") echo '{"default_branch":"main"}' ;;
  *"POST repos/you/shop/pulls") cat > "$d/made"; [ -e "$d/no-drafts" ] && grep -q '"draft":true' "$d/made" && { echo 'gh: Draft pull requests are not supported in this repository. (HTTP 422)' >&2; exit 1; }
     [ -e "$d/no-create" ] && { echo 'no permission' >&2; exit 1; }
     echo '{"number":7,"html_url":"https://github.com/you/shop/pull/7","base":{"ref":"main"}}' ;;
  *reviews) n=$(ls "$d" | grep -c '^review'); cat > "$d/review$n"
     if [ -e "$d/picky" ] && ! grep -q '"comments":\[\]' "$d/review$n"; then echo 'gh: Unprocessable Entity (HTTP 422)' >&2; exit 1; fi; echo '{}' ;;
  *"POST graphql"*) cat > "$d/asked"; if grep -q '"query":"mutation' "$d/asked"; then cat "$d/settled"; else cat "$d/threads"; fi ;;
  *"POST repos/you/shop/pulls/4/comments") cat > "$d/new-comment"; echo '{}' ;;
  *replies|*"POST repos/you/shop/issues"*) echo "$6" > "$d/reply-to"; cat > "$d/reply"; echo '{}' ;;
  *PATCH*) cat > "$d/closed"; echo '{}' ;;
esac
"#);
            let glab = script(&dir.join("glab"), r#"
case "$1 $5 $6" in
  auth*) [ ! -e "$d/signed-out" ] ;;
  *"GET user") echo '{"username":"bob"}' ;;
  *"PUT projects/group%2Fsub%2Fshop/merge_requests/3/discussions/"*) echo "$6" > "$d/settled-at"; cat > "$d/settled"; echo '{}' ;;
  *"GET projects/group%2Fsub%2Fshop") echo '{"default_branch":"main"}' ;;
  *"GET projects/group%2Fsub%2Fshop/merge_requests?"*) cat "$d/mrs" 2>/dev/null || echo '[{"iid":2,"web_url":"fork","target_branch":"main","source_project_id":9,"target_project_id":1}]' ;;
  *"POST projects/group%2Fsub%2Fshop/merge_requests") cat > "$d/made"; echo '{"iid":3,"web_url":"https://gitlab.com/x/3","target_branch":"main"}' ;;
  *"GET projects/group%2Fsub%2Fshop/merge_requests/3")
     echo "{\"diff_refs\":{\"base_sha\":\"b\",\"start_sha\":\"s\",\"head_sha\":\"$(git rev-parse HEAD)\"}}" ;;
  *"GET projects/group%2Fsub%2Fshop/merge_requests/3/discussions"*) cat "$d/threads" ;;
  *discussions/*/notes) echo "$6" > "$d/reply-to"; cat > "$d/reply"; echo '{}' ;;
  *discussions) n=$(ls "$d" | grep -c '^review'); cat > "$d/review$n"
     if grep -q '"new_path":"refused' "$d/review$n"; then echo 'glab: 400 Bad request' >&2; exit 1; fi; echo '{}' ;;
  *notes) cat > "$d/note"; echo '{}' ;;
esac
"#);
            let repo = RepoHandle::open(work.display().to_string()).unwrap();
            let w = Self { dir, work, repo, tools: Tools { gh: Some(gh), glab: Some(glab) } };
            w.write("a.txt", &(1..=9).map(|n| format!("line {n}\n")).collect::<String>());
            w.git(&["add", "-A"]);
            w.git(&["commit", "-q", "-m", "init"]);
            w.git(&["push", "-q", "-u", "origin", "main"]);
            w
        }

        fn open(&self, draft: &PullRequestDraft) -> Result<PullRequest, CoreError> {
            match open(&self.repo, &self.tools, draft, &StopSignal::new())? {
                PullRequestOutcome::Open { pull_request } => Ok(pull_request),
                other => panic!("{other:?}"),
            }
        }

        fn post(&self, pr: &PullRequest, comments: &[ReviewComment], signed: bool) -> u32 {
            let site = Site::of(&self.work, &self.tools).unwrap();
            let cover = Cover { message: "", agent: "Claude", signed };
            post(&self.work, &site, pr, comments, &cover, &StopSignal::new(), |c| Ok(Some(c.line))).unwrap()
        }

        /// Posts to an open pull request, as `review_pull_request` does.
        fn review_open(&self, pr: &PullRequest, comments: &[ReviewComment], message: &str, signed: bool) -> Result<u32, CoreError> {
            let site = Site::of(&self.work, &self.tools).unwrap();
            let cover = Cover { message, agent: "Claude", signed };
            post_there(&self.work, &site, pr, "origin/main", comments, &cover, &StopSignal::new())
        }

        fn read(&self, file: &str) -> Value {
            serde_json::from_str(&fs::read_to_string(self.dir.join(file)).unwrap()).unwrap()
        }

        fn hook(&self, name: &str, body: &str) {
            let hook = self.work.join(".git/hooks").join(name);
            fs::create_dir_all(hook.parent().unwrap()).unwrap();
            fs::write(&hook, format!("#!/bin/sh\n{body}\n")).unwrap();
            fs::set_permissions(&hook, fs::Permissions::from_mode(0o755)).unwrap();
        }

        /// Opens a pull request and stops it as soon as `file` is there.
        fn stop_at(&self, draft: &PullRequestDraft, file: &Path) -> Result<PullRequestOutcome, CoreError> {
            let stop = StopSignal::new();
            thread::scope(|s| {
                s.spawn(|| {
                    while !file.exists() {
                        thread::sleep(Duration::from_millis(10));
                    }
                    stop.stop();
                });
                open(&self.repo, &self.tools, draft, &stop)
            })
        }

        fn git(&self, args: &[&str]) -> String {
            git(&self.work, args, &[]).unwrap().trim().to_string()
        }

        fn write(&self, file: &str, text: &str) {
            fs::write(self.work.join(file), text).unwrap();
        }

        fn draft(&self, place: PullRequestPlace, paths: &[&str]) -> PullRequestDraft {
            PullRequestDraft { place, base: "main".into(), title: "Better a".into(), body: "Why".into(), paths: paths.iter().map(|p| p.to_string()).collect(), pick: None, signed: false, unfinished: false }
        }

        fn review(&self, n: u32) -> Value {
            self.read(&format!("review{n}"))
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

    fn script(path: &Path, body: &str) -> PathBuf {
        fs::write(path, format!("#!/bin/sh\nd=$(dirname \"$0\")\necho \"$*\" >> \"$d/calls\"\n{body}")).unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o755)).unwrap();
        path.to_path_buf()
    }

    fn new(name: &str) -> PullRequestPlace {
        PullRequestPlace::NewBranch { name: name.into(), from_base: true }
    }

    fn comment(path: &str, line: u32, code: &str) -> ReviewComment {
        ReviewComment {
            path: path.into(), line, removed: false, code: code.into(), severity: Severity::High, loosens_test: false, title: "Ask @ada".into(),
            body: "Use `@Test`".into(), suggestion: None, original: None,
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
        let pr = w.open(&w.draft(new("better"), &["a.txt", "new.txt"])).unwrap();
        assert_eq!((pr.number, pr.url.as_str()), (7, "https://github.com/you/shop/pull/7"));
        assert_eq!(w.git(&["status", "--porcelain"]), "?? mine.txt");
        assert_eq!(w.git(&["log", "-1", "--format=%s"]), "Better a");
        assert_eq!(w.git(&["rev-parse", "origin/better"]), pr.head);
        assert_eq!(w.git(&["rev-parse", "--abbrev-ref", "better@{u}"]), "origin/better");
        let made = w.read("made");
        assert_eq!((&made["head"], &made["base"], &made["title"], &made["body"]), (&json!("better"), &json!("main"), &json!("Better a"), &json!("Why")));
        assert_eq!(w.repo.undo_label(), None, "it is on the remote");

        let mut fix = comment("a.txt", 5, "better 5");
        (fix.suggestion, fix.original) = (Some("4\n5".into()), Some("line 4\nbetter 5".into()));
        let gone = comment("a.txt", 5, "never there");
        assert_eq!(w.post(&pr, &[fix, comment("new.txt", 1, "fresh"), gone], true), 1);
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
        let pr = w.open(&w.draft(new("stale"), &["a.txt"])).unwrap();
        let mut fix = comment("a.txt", 5, "better 5");
        (fix.suggestion, fix.original) = (Some("4\n5".into()), Some("line 4\nbetter 5".into()));
        w.post(&pr, &[fix], true);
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
        w.hook("pre-push", "echo 'tests fail' >&2; exit 1");
        let e = w.open(&w.draft(new("better"), &["a.txt", "new.txt"])).unwrap_err().to_string();
        assert!(e.contains("tests fail"), "{e}");
        assert_eq!(w.state(), before);
        assert_eq!(w.git(&["show", ":a.txt"]), "staged");
        assert_eq!(fs::read_to_string(w.work.join("a.txt")).unwrap(), "staged\nand not\n");

        // The same on the branch that is checked out.
        w.git(&["switch", "-q", "-c", "here"]);
        let before = w.state();
        assert!(w.open(&w.draft(PullRequestPlace::Current, &["a.txt"])).is_err());
        assert_eq!(w.state(), before);
        assert!(!fs::read_to_string(w.dir.join("calls")).unwrap().contains("POST"));
    }

    #[test]
    fn the_branch_can_be_the_current_one_and_its_pull_request_open_already() {
        let w = World::new("current");
        let same = w.open(&w.draft(PullRequestPlace::Current, &[])).unwrap_err().to_string();
        assert!(same.contains("from main to itself"), "{same}");
        w.git(&["switch", "-q", "-c", "work"]);
        let empty = w.open(&w.draft(PullRequestPlace::Current, &[])).unwrap_err().to_string();
        assert!(empty.contains("no commits"), "{empty}");
        fs::remove_file(w.work.join("a.txt")).unwrap();
        w.write("b.txt", "b\n");
        fs::write(w.dir.join("no-create"), "").unwrap();
        let e = w.open(&w.draft(PullRequestPlace::Current, &["a.txt", "b.txt"])).unwrap_err().to_string();
        assert!(e.contains("work was pushed") && e.contains("no permission"), "{e}");
        assert_eq!(w.git(&["status", "--porcelain"]), "", "the deleted file is committed too");

        // Trying again needs nothing new to commit. A fork's branch of the same name is not ours.
        fs::write(w.dir.join("open"), r#"[{"number":3,"html_url":"u3","base":{"ref":"main","repo":{"id":1}},"head":{"repo":{"id":2}}},{"number":4,"html_url":"u4","base":{"ref":"main","repo":{"id":1}},"head":{"repo":{"id":1}}}]"#).unwrap();
        assert_eq!(w.open(&w.draft(PullRequestPlace::Current, &[])).unwrap().number, 4);
    }

    #[test]
    fn the_template_is_found_whatever_its_case() {
        let w = World::new("template");
        assert_eq!(template(&w.work), "");
        fs::create_dir_all(w.work.join(".github")).unwrap();
        w.write(".github/PULL_REQUEST_TEMPLATE.md", "## Why\n");
        assert_eq!(template(&w.work), "## Why\n");
        // A link is followed within the repository only.
        fs::remove_file(w.work.join(".github/PULL_REQUEST_TEMPLATE.md")).unwrap();
        w.write("template.md", "## What\n");
        for (to, text) in [("../template.md", "## What\n"), ("../../elsewhere.md", "")] {
            fs::write(w.dir.join("elsewhere.md"), "not of this repository").unwrap();
            let link = w.work.join(".github/pull_request_template.md");
            std::os::unix::fs::symlink(to, &link).unwrap();
            assert!(link.exists(), "{to}");
            assert_eq!(template(&w.work), text, "{to}");
            fs::remove_file(link).unwrap();
        }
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
        w.open(&draft).unwrap();
        assert_eq!(w.git(&["log", "--format=%s", "origin/main..origin/picked"]), "wanted");

        // One that doesn't apply there leaves nothing behind.
        w.git(&["switch", "-q", "main"]);
        w.write("b.txt", "b\nb2\n");
        w.git(&["commit", "-q", "-am", "needs the first"]);
        let before = w.state();
        let mut draft = w.draft(new("conflict"), &[]);
        draft.pick = Some(w.git(&["rev-parse", "HEAD"]));
        assert!(w.open(&draft).is_err());
        assert_eq!(w.state(), before);
    }

    #[test]
    fn when_github_refuses_a_line_all_comments_go_in_the_text() {
        let w = World::new("refused");
        w.write("b.txt", "b\n");
        let pr = w.open(&w.draft(new("b"), &["b.txt"])).unwrap();
        fs::write(w.dir.join("picky"), "").unwrap();
        assert_eq!(w.post(&pr, &[comment("b.txt", 1, "b")], true), 1);
        assert!(w.review(1)["body"].as_str().unwrap().contains("Ask @"));
    }

    #[test]
    fn a_hook_finds_its_files_by_pattern_and_names_stay_names() {
        let w = World::new("hook-pattern");
        w.write("[ab].txt", "wanted\n");
        w.write("a.txt", "not this one\n");
        let seen = w.dir.join("seen");
        w.hook("pre-commit", &format!("git diff --cached --name-only -- '*.txt' > '{}'", seen.display()));
        w.open(&w.draft(new("better"), &["[ab].txt"])).unwrap();
        assert_eq!(fs::read_to_string(&seen).unwrap(), "[ab].txt\n");
        assert_eq!(w.git(&["show", "--format=", "--name-only", "better"]).trim(), "[ab].txt");
    }

    #[test]
    fn stopped_before_the_push_everything_is_as_before() {
        for (name, hook) in [("commit", "pre-commit"), ("push", "pre-push")] {
            let w = World::new(&format!("stop-{name}"));
            w.write("a.txt", "changed\n");
            w.write("new.txt", "fresh\n");
            let (before, there) = (w.state(), w.dir.join("there"));
            w.hook(hook, &format!("touch '{}'; sleep 20", there.display()));
            let start = std::time::Instant::now();
            let e = w.stop_at(&w.draft(new("better"), &["a.txt", "new.txt"]), &there).unwrap_err();
            assert!(is_stopped(&e), "{e}");
            assert!(start.elapsed() < Duration::from_secs(10));
            assert_eq!(w.state(), before);
            assert_eq!(fs::read_to_string(w.work.join("new.txt")).unwrap(), "fresh\n");
            assert_eq!(w.git(&["ls-remote", "origin", "better"]), "");
            assert!(!w.work.join(".git/index.lock").exists());
        }
    }

    #[test]
    fn stopped_after_the_push_it_says_what_is_there() {
        let w = World::new("stop-late");
        w.write("a.txt", "changed\n");
        let there = w.dir.join("there");
        let hook = w.dir.join("remote.git/hooks/post-receive");
        fs::create_dir_all(hook.parent().unwrap()).unwrap();
        script(&hook, &format!("touch '{}'; sleep 1", there.display()));
        let out = w.stop_at(&w.draft(new("better"), &["a.txt"]), &there).unwrap();
        let PullRequestOutcome::Stopped { remote, branch, head, created } = out else { panic!("{out:?}") };
        assert_eq!((remote.as_str(), branch.as_str(), created), ("origin", "better", true));
        assert!(!w.dir.join("made").exists());
        assert!(w.git(&["ls-remote", "origin", "better"]).starts_with(&head));
        assert!(w.repo.delete_pushed_branch(remote.clone(), branch.clone(), "0".repeat(39) + "1").is_err(), "it has other commits");
        w.repo.delete_pushed_branch(remote, branch, head.clone()).unwrap();
        assert_eq!(w.git(&["ls-remote", "origin", "better"]), "");
        assert_eq!(w.git(&["rev-parse", "better"]), head, "the one here stays");
    }

    #[test]
    fn the_discussion_on_github_is_read_and_answered() {
        let w = World::new("discussion");
        assert_eq!(discussion::read(&w.repo, &w.tools).unwrap(), None, "no pull request");
        w.git(&["switch", "-q", "-c", "work"]);
        w.write("a.txt", &(1..=9).map(|n| if n == 5 { "new 5\n".into() } else { format!("line {n}\n") }).collect::<String>());
        w.git(&["commit", "-q", "-am", "change"]);
        fs::write(w.dir.join("open"), r#"[{"number":4,"html_url":"u4","base":{"ref":"main","repo":{"id":1}},"head":{"repo":{"id":1}}}]"#).unwrap();
        let note = |id: u32, time: &str, more: &str| format!(r#"{{"databaseId":{id},"author":{{"login":"ada"}},"body":"b{id}","createdAt":"2026-01-0{time}T00:00:00Z","url":"u/{id}"{more}}}"#);
        let page = r#""pageInfo":{"hasPreviousPage":false}"#;
        let thread = |line: &str, side: &str, resolved: bool, notes: String| {
            format!(r#"{{"id":"PRRT_{resolved}","isResolved":{resolved},"viewerCanResolve":true,"viewerCanUnresolve":false,"resolvedBy":{{"login":"bob"}},"path":"a.txt","line":{line},"originalLine":5,"diffSide":"{side}","comments":{{"nodes":[{notes}]}}}}"#)
        };
        fs::write(w.dir.join("threads"), format!(
            r#"{{"data":{{"viewer":{{"login":"me"}},"repository":{{"pullRequest":{{"comments":{{{page},"nodes":[{}]}},"reviews":{{{page},"nodes":[{},{},{}]}},"reviewThreads":{{"pageInfo":{{"hasPreviousPage":true}},"nodes":[{},{},{}]}}}}}}}}}}"#,
            note(1, "3", ""),
            note(2, "1", r#","state":"APPROVED""#).replace("b2", ""),
            note(3, "1", r#","state":"COMMENTED""#).replace("b3", ""),
            note(4, "1", r#","state":"PENDING""#),
            thread("5", "RIGHT", false, note(5, "2", r#","diffHunk":"@@ -1 +1 @@\n line 4\n+new 5""#) + "," + &note(6, "4", "")),
            thread("null", "LEFT", true, note(7, "5", r#","diffHunk":"@@ -1 +1 @@\n-line 5""#).replace(r#"{"login":"ada"}"#, "null")),
            thread("5", "RIGHT", false, note(8, "1", r#","state":"PENDING""#)),
        )).unwrap();
        let d = discussion::read(&w.repo, &w.tools).unwrap().unwrap();
        assert!(w.read("asked")["variables"] == json!({ "owner": "you", "name": "shop", "number": 4 }) && d.cut);
        let got: Vec<_> = d.threads.iter().map(|t| (t.id.as_str(), t.notes.len(), t.resolved, t.threaded, t.notes[0].author.as_str())).collect();
        assert_eq!(got, [("u/2", 1, false, false, "ada"), ("5", 2, false, true, "ada"), ("u/1", 1, false, false, "ada"), ("7", 1, true, true, "ghost")]);
        assert_eq!(d.threads[0].notes[0].verdict, Some(Verdict::Approved));
        let settles: Vec<_> = d.threads.iter().map(|t| (t.settles.as_deref(), t.resolved_by.as_deref())).collect();
        assert_eq!((d.me.as_str(), settles), ("me", vec![(None, None), (Some("PRRT_false"), None), (None, None), (None, Some("bob"))]), "the last one is not the user's to reopen");
        let files = w.repo.branch_files("main".into()).unwrap();
        let diff = w.repo.branch_file_diff("main".into(), files[0].clone()).unwrap();
        let places = place_threads(diff.clone(), d.threads.clone());
        let line = |p: &Option<crate::CommentPlace>| p.map(|p| diff.hunks[p.hunk as usize].lines[p.line as usize].text.clone());
        assert_eq!(places.iter().map(line).collect::<Vec<_>>(), [None, Some("new 5".into()), None, Some("line 5".into())]);

        let site = Site::of(&w.work, &w.tools).unwrap();
        discussion::answer(&site, 4, Some("5"), " Done \n").unwrap();
        assert_eq!((fs::read_to_string(w.dir.join("reply-to")).unwrap().trim(), &w.read("reply")["body"]), ("repos/you/shop/pulls/4/comments/5/replies", &json!("Done")));
        discussion::answer(&site, 4, None, "All of it").unwrap();
        assert_eq!(fs::read_to_string(w.dir.join("reply-to")).unwrap().trim(), "repos/you/shop/issues/4/comments");
        assert!(discussion::answer(&site, 4, None, " ").is_err() && discussion::answer(&site, 4, Some("5/../6"), "x").is_err());

        fs::write(w.dir.join("settled"), r#"{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}"#).unwrap();
        discussion::settle(&site, 4, "PRRT_false", true).unwrap();
        assert_eq!(w.read("asked")["variables"], json!({ "id": "PRRT_false" }));
        assert!(w.read("asked")["query"].as_str().unwrap().contains("resolveReviewThread(input: { threadId: $id })"));
        fs::write(w.dir.join("settled"), r#"{"data":{"unresolveReviewThread":null},"errors":[{"message":"Not yours"}]}"#).unwrap();
        assert!(discussion::settle(&site, 4, "PRRT_false", false).unwrap_err().to_string().contains("Not yours"));

        // A new one is on the line as it is on the site, whatever was committed here since.
        w.git(&["push", "-q", "origin", "work"]);
        let pushed = w.git(&["rev-parse", "HEAD"]);
        let mut lines = fs::read_to_string(w.work.join("a.txt")).unwrap();
        lines.insert_str(0, "not pushed\n");
        w.write("a.txt", &lines);
        w.git(&["commit", "-q", "-am", "later"]);
        let at = |line: u32, removed: bool, code: &str| ThreadLine { path: "a.txt".into(), line: Some(line), removed, code: Some(code.into()), place: LinePlace::Exact };
        discussion::comment(&w.work, &site, &d.pull_request, "main", &at(6, false, "new 5"), "Why 5?").unwrap();
        assert_eq!(w.read("new-comment"), json!({ "body": "Why 5?", "commit_id": pushed, "path": "a.txt", "line": 5, "side": "RIGHT" }));
        discussion::comment(&w.work, &site, &d.pull_request, "main", &at(5, true, "line 5"), "Old").unwrap();
        assert_eq!((&w.read("new-comment")["line"], &w.read("new-comment")["side"]), (&json!(5), &json!("LEFT")));
        let e = discussion::comment(&w.work, &site, &d.pull_request, "main", &at(1, false, "not pushed"), "x").unwrap_err().to_string();
        assert!(e.contains("push first"), "{e}");
        fs::write(w.dir.join("signed-out"), "").unwrap();
        assert_eq!(discussion::read(&w.repo, &w.tools).unwrap(), None);
    }

    #[test]
    fn lines_with_the_same_text_are_not_mixed_up() {
        let w = World::new("discussion-same");
        w.git(&["switch", "-q", "-c", "work"]);
        // Every second line is the same.
        let text = |from: u32| (from..=40).map(|n| if n % 2 == 0 { "}\n".into() } else { format!("f{n}\n") }).collect::<String>();
        w.write("b.txt", &text(1));
        w.git(&["add", "-A"]);
        w.git(&["commit", "-q", "-m", "b"]);
        w.git(&["push", "-q", "origin", "work"]);
        let pushed = w.git(&["rev-parse", "HEAD"]);
        fs::write(w.dir.join("open"), r#"[{"number":4,"html_url":"u4","base":{"ref":"main","repo":{"id":1}},"head":{"repo":{"id":1}}}]"#).unwrap();
        // Six lines more on top here, and line 10 of what was pushed is changed.
        w.write("b.txt", &("new\n".repeat(6) + &text(1).replacen("f9\n}\n", "f9\n} // end\n", 1)));
        w.git(&["commit", "-q", "-am", "later"]);
        let site = Site::of(&w.work, &w.tools).unwrap();
        let pr = PullRequest { number: 4, url: "".into(), base: "main".into(), branch: "work".into(), head: w.git(&["rev-parse", "HEAD"]), title: "".into(), author: "".into() };
        let at = |line: u32, code: &str| ThreadLine { path: "b.txt".into(), line: Some(line), removed: false, code: Some(code.into()), place: LinePlace::Exact };
        discussion::comment(&w.work, &site, &pr, "main", &at(26, "}"), "x").unwrap();
        assert_eq!(w.read("new-comment")["line"], json!(20));
        for (line, code) in [(3, "new"), (16, "} // end"), (26, "f19")] {
            assert!(discussion::comment(&w.work, &site, &pr, "main", &at(line, code), "x").unwrap_err().to_string().contains("push first"), "{line}");
        }

        let thread = |id: u32, line: &str| format!(
            r#"{{"isResolved":false,"path":"b.txt","line":{line},"originalLine":20,"diffSide":"RIGHT","comments":{{"nodes":[{{"databaseId":{id},"author":null,"body":"b","createdAt":"{id}","url":"","diffHunk":"@@\n+}}","originalCommit":{{"oid":"{pushed}"}}}}]}}}}"#);
        fs::write(w.dir.join("threads"), format!(
            r#"{{"data":{{"repository":{{"pullRequest":{{"headRefOid":"{pushed}","reviewThreads":{{"nodes":[{},{},{}]}}}}}}}}}}"#,
            thread(1, "20"), thread(2, "null"), thread(3, "10"))).unwrap();
        let d = discussion::read(&w.repo, &w.tools).unwrap().unwrap();
        let lines: Vec<_> = d.threads.iter().map(|t| t.at.as_ref().map(|a| (a.line, a.place)).unwrap()).collect();
        assert_eq!(lines, [(Some(26), LinePlace::Exact), (Some(26), LinePlace::Exact), (Some(10), LinePlace::Gone)]);
        let files = w.repo.branch_files("main".into()).unwrap();
        let diff = w.repo.branch_file_diff("main".into(), files[0].clone()).unwrap();
        assert_eq!(place_threads(diff, d.threads.clone()).iter().map(|p| p.map(|p| p.line)).collect::<Vec<_>>(), [Some(25), Some(25), None]);
        // Compared with what was pushed, line 26 isn't among the changes, but others with its text are.
        w.git(&["branch", "-q", "near", &pushed]);
        let files = w.repo.branch_files("near".into()).unwrap();
        let diff = w.repo.branch_file_diff("near".into(), files[0].clone()).unwrap();
        assert!(diff.hunks.iter().flat_map(|h| &h.lines).any(|l| l.text == "}" && l.new_line.is_some()));
        assert_eq!(place_threads(diff, d.threads), [None; 3]);

        // A removed line is counted in the commit the branch started from, which moves when the base is merged in.
        w.git(&["switch", "-q", "main"]);
        w.write("a.txt", &("top\n".repeat(2) + &(1..=9).map(|n| format!("line {n}\n")).collect::<String>()));
        w.git(&["commit", "-q", "-am", "base"]);
        w.git(&["push", "-q", "origin", "main"]);
        w.git(&["switch", "-q", "work"]);
        w.git(&["merge", "-q", "--no-edit", "main"]);
        fs::write(w.dir.join("threads"), format!(
            r#"{{"data":{{"repository":{{"pullRequest":{{"headRefOid":"{pushed}","reviewThreads":{{"nodes":[{}]}}}}}}}}}}"#,
            thread(1, "5").replace("b.txt", "a.txt").replace("RIGHT", "LEFT").replace("+}", "-line 5"))).unwrap();
        let at = discussion::read(&w.repo, &w.tools).unwrap().unwrap().threads[0].at.clone().unwrap();
        assert_eq!((at.line, at.place), (Some(7), LinePlace::Exact));
    }

    #[test]
    fn the_discussion_on_gitlab_is_read_and_answered() {
        let w = World::at("discussion-gitlab", "git@gitlab.com:group/sub/shop.git");
        w.git(&["switch", "-q", "-c", "work"]);
        let head = w.git(&["rev-parse", "HEAD"]);
        fs::write(w.dir.join("mrs"), r#"[{"iid":3,"web_url":"https://gitlab.com/x/3","target_branch":"main","source_project_id":1,"target_project_id":1}]"#).unwrap();
        fs::write(w.dir.join("threads"), format!(r#"[
            {{"id":"s1","notes":[{{"id":1,"system":true,"body":"added 1 commit","author":{{"username":"ada"}},"created_at":"2026-01-01"}}]}},
            {{"id":"c2","notes":[{{"id":2,"system":false,"body":"Why?","author":{{"username":"ada"}},"created_at":"2026-01-02","resolvable":true,"resolved":true,"resolved_by":{{"username":"bob"}},
              "position":{{"new_path":"a.txt","old_path":"a.txt","new_line":3,"old_line":3,"head_sha":"{head}","base_sha":"{head}"}}}}]}},
            {{"id":"d3","notes":[{{"id":3,"system":false,"body":"Fine","author":{{"username":"bob"}},"created_at":"2026-01-03","resolvable":false}}]}}]"#)).unwrap();
        let d = discussion::read(&w.repo, &w.tools).unwrap().unwrap();
        assert_eq!(d.threads.iter().map(|t| (t.id.as_str(), t.resolved)).collect::<Vec<_>>(), [("c2", true), ("d3", false)]);
        assert_eq!((d.me.as_str(), d.threads[0].resolved_by.as_deref(), d.threads[0].settles.as_deref(), d.threads[1].settles.as_deref()), ("bob", Some("bob"), Some("c2"), None));
        discussion::settle(&Site::of(&w.work, &w.tools).unwrap(), 3, "c2", false).unwrap();
        assert_eq!(fs::read_to_string(w.dir.join("settled-at")).unwrap().trim(), "projects/group%2Fsub%2Fshop/merge_requests/3/discussions/c2");
        assert_eq!(w.read("settled"), json!({ "resolved": false }));
        assert!(discussion::settle(&Site::of(&w.work, &w.tools).unwrap(), 3, "c2/../x", true).is_err());
        assert_eq!(d.threads[0].at, Some(ThreadLine { path: "a.txt".into(), line: Some(3), removed: false, code: Some("line 3".into()), place: LinePlace::Exact }));
        assert_eq!((d.threads[1].notes[0].url.as_str(), d.cut), ("https://gitlab.com/x/3#note_3", false));
        discussion::answer(&Site::of(&w.work, &w.tools).unwrap(), 3, Some("c2"), "Because").unwrap();
        assert_eq!(fs::read_to_string(w.dir.join("reply-to")).unwrap().trim(), "projects/group%2Fsub%2Fshop/merge_requests/3/discussions/c2/notes");

        w.write("a.txt", &(1..=9).map(|n| if n == 5 { "new 5\n".into() } else { format!("line {n}\n") }).collect::<String>());
        w.git(&["commit", "-q", "-am", "change"]);
        w.git(&["push", "-q", "origin", "work"]);
        let at = ThreadLine { path: "a.txt".into(), line: Some(4), removed: false, code: Some("line 4".into()), place: LinePlace::Exact };
        discussion::comment(&w.work, &Site::of(&w.work, &w.tools).unwrap(), &d.pull_request, "main", &at, "Here").unwrap();
        let sent = w.review(0);
        assert_eq!((&sent["body"], &sent["position"]["old_line"], &sent["position"]["new_line"]), (&json!("Here"), &json!(4), &json!(4)));
    }

    #[test]
    fn an_open_pull_request_is_reviewed_without_a_push() {
        let w = World::new("review-open");
        w.git(&["switch", "-q", "-c", "work"]);
        let text = |fifth: &str| (1..=9).map(|n| if n == 5 { format!("{fifth}\n") } else { format!("line {n}\n") }).collect::<String>();
        w.write("a.txt", &text("new 5"));
        w.write("same.txt", "}\nx\n}\n");
        w.git(&["add", "-A"]);
        w.git(&["commit", "-q", "-m", "change"]);
        // The site is one commit ahead: two lines more on top.
        let reviewed = w.git(&["rev-parse", "HEAD"]);
        w.write("a.txt", &format!("top\ntop\n{}", text("new 5")));
        w.git(&["commit", "-q", "-am", "by a colleague"]);
        w.git(&["push", "-q", "origin", "work"]);
        let there = w.git(&["rev-parse", "HEAD"]);
        w.git(&["reset", "-q", "--hard", &reviewed]);
        w.git(&["update-ref", "refs/remotes/origin/work", &reviewed]);
        fs::write(w.dir.join("open"), r#"[{"number":4,"html_url":"u4","title":"Better a","user":{"login":"ada"},"base":{"ref":"main","repo":{"id":1}},"head":{"repo":{"id":1}}}]"#).unwrap();
        let site = Site::of(&w.work, &w.tools).unwrap();
        let pr = site.open_for("work", &reviewed).unwrap().unwrap();
        assert_eq!((pr.title.as_str(), pr.author.as_str()), ("Better a", "ada"));
        assert_eq!(compared_with(&w.work, &site, &pr).unwrap(), "origin/main");
        assert_eq!(w.git(&["rev-parse", "origin/work"]), there, "so that the app can tell that there is more");

        let before = w.state();
        assert_eq!(w.review_open(&pr, &[comment("a.txt", 5, "new 5")], " Nice, @ada \n", true).unwrap(), 0);
        let r = w.review(0);
        assert_eq!((&r["commit_id"], &r["event"]), (&json!(there), &json!("COMMENT")));
        assert_eq!((&r["comments"][0]["path"], &r["comments"][0]["line"]), (&json!("a.txt"), &json!(7)));
        assert_eq!(r["body"], json!("Nice, @ada\n\n🐙 **Otto Agent** reviewed this change with Claude. Suggestions: 1."));

        // The branch here is ahead now. What isn't on the site goes in the text, never to a line that only looks the same.
        w.write("same.txt", "}\nx\n}\ny\n}\n");
        w.git(&["commit", "-q", "-am", "mine"]);
        assert_eq!(w.review_open(&pr, &[comment("same.txt", 5, "}"), comment("a.txt", 5, "new 5")], "Two things", false).unwrap(), 1);
        let r = w.review(1);
        assert_eq!(r["comments"].as_array().unwrap().len(), 1);
        let body = r["body"].as_str().unwrap();
        assert!(body.starts_with("Two things\n\n---\n`same.txt`, line 5") && !body.contains("Otto"), "{body}");

        // Without suggestions it is a message; without either it is nothing.
        assert_eq!(w.review_open(&pr, &[], "Looks good", true).unwrap(), 0);
        assert_eq!(w.read("reply"), json!({ "body": "Looks good" }));
        assert!(matches!(w.review_open(&pr, &[], " ", true), Err(CoreError::Coded { code, .. }) if code == "reply_empty"));

        w.git(&["reset", "-q", "--hard", &reviewed]);
        assert_eq!(w.state(), before);
        assert!(w.git(&["ls-remote", "origin", "work"]).starts_with(&there), "nothing is pushed");
        assert_eq!(w.repo.undo_label(), None);
    }

    #[test]
    fn an_open_merge_request_is_reviewed_without_a_push() {
        let w = World::at("review-open-gitlab", "git@gitlab.com:group/sub/shop.git");
        // It goes to another branch than the default one.
        w.git(&["switch", "-q", "-c", "next"]);
        w.write("next.txt", "next\n");
        w.git(&["add", "-A"]);
        w.git(&["commit", "-q", "-m", "next"]);
        w.git(&["push", "-q", "origin", "next"]);
        w.git(&["switch", "-q", "-c", "work"]);
        w.write("a.txt", "one\n");
        w.git(&["commit", "-q", "-am", "change"]);
        w.git(&["push", "-q", "origin", "work"]);
        fs::write(w.dir.join("mrs"), r#"[{"iid":3,"web_url":"u3","title":"Work","author":{"username":"ada"},"target_branch":"next","source_project_id":1,"target_project_id":1}]"#).unwrap();
        let site = Site::of(&w.work, &w.tools).unwrap();
        let pr = site.open_for("work", "").unwrap().unwrap();
        assert_eq!((pr.title.as_str(), pr.author.as_str()), ("Work", "ada"));
        let base = compared_with(&w.work, &site, &pr).unwrap();
        assert_eq!(base, "origin/next");
        assert_eq!(w.repo.branch_files(base).unwrap().iter().map(|f| f.path.as_str()).collect::<Vec<_>>(), ["a.txt"]);
        assert_eq!(w.review_open(&pr, &[comment("a.txt", 1, "one")], "Thanks", true).unwrap(), 0);
        assert_eq!(w.review(0)["position"]["new_line"], json!(1));
        assert!(w.read("note")["body"].as_str().unwrap().starts_with("Thanks\n\n🐙 **Otto Agent**"));
    }

    #[test]
    fn otto_agent_is_named_only_when_asked() {
        let w = World::new("signed");
        w.write("a.txt", "one\n");
        let mut draft = w.draft(new("signed"), &["a.txt"]);
        draft.signed = true;
        let pr = w.open(&draft).unwrap();
        assert!(w.git(&["log", "-1", "--format=%B"]).ends_with(CO_AUTHOR));
        w.post(&pr, &[comment("a.txt", 1, "one"), comment("a.txt", 1, "gone")], false);
        assert!(!w.review(0).to_string().contains("Otto"), "{}", w.review(0));
        w.write("a.txt", "two\n");
        w.open(&w.draft(PullRequestPlace::Current, &["a.txt"])).unwrap();
        assert_eq!(w.git(&["log", "-1", "--format=%B"]), "Better a");
    }

    #[test]
    fn a_draft_is_opened_as_one() {
        for (name, url, title, flag) in [
            ("draft-github", "git@github.com:you/shop.git", "Better a", json!(true)),
            ("draft-gitlab", "git@gitlab.com:group/sub/shop.git", "Draft: Better a", Value::Null),
        ] {
            let w = World::at(name, url);
            w.write("a.txt", "one\n");
            let mut draft = w.draft(new("better"), &["a.txt"]);
            draft.unfinished = true;
            w.open(&draft).unwrap();
            assert_eq!((&w.read("made")["title"], &w.read("made")["draft"]), (&json!(title), &flag));
            assert_eq!(w.git(&["log", "-1", "--format=%s"]), "Better a", "the commit isn't one");
        }
        let w = World::new("no-drafts");
        fs::write(w.dir.join("no-drafts"), "").unwrap();
        w.write("a.txt", "one\n");
        let mut draft = w.draft(new("better"), &["a.txt"]);
        draft.unfinished = true;
        assert!(matches!(w.open(&draft), Err(CoreError::Coded { code, .. }) if code == "pr_no_drafts"));
        (draft.place, draft.unfinished) = (PullRequestPlace::Current, false);
        draft.paths.clear();
        assert_eq!(w.open(&draft).unwrap().number, 7);

        let site = Site::of(&World::at("draft-title", "git@gitlab.com:group/sub/shop.git").work, &Tools { gh: None, glab: None }).unwrap();
        assert_eq!([site.titled("draft: é", true), site.titled("é", true), site.titled("é", false)], ["draft: é", "Draft: é", "é"]);
    }

    #[test]
    fn a_merge_request_on_gitlab() {
        let w = World::at("gitlab", "git@gitlab.com:group/sub/shop.git");
        w.write("a.txt", "line 1\nline 2\nline 3\nline 4\nbetter 5\nline 6\nline 7\nline 8\nline 9\n");
        w.write("refused.txt", "no\n");
        let s = setup(&w.repo, &w.tools).unwrap();
        assert_eq!((s.forge, s.ready, s.repository.as_str(), s.default_base.as_str()), (Forge::GitLab, true, "gitlab.com/group/sub/shop", "main"));
        assert_eq!(s.existing, None, "a fork's");
        let pr = w.open(&w.draft(new("better"), &["a.txt", "refused.txt"])).unwrap();
        assert_eq!((pr.number, pr.url.as_str(), &w.read("made")["source_branch"]), (3, "https://gitlab.com/x/3", &json!("better")));
        let mut fix = comment("a.txt", 5, "better 5");
        (fix.suggestion, fix.original) = (Some("4\n5".into()), Some("line 4\nbetter 5".into()));
        assert_eq!(w.post(&pr, &[fix, comment("refused.txt", 1, "no")], true), 1);
        let r = w.review(0);
        let p = &r["position"];
        assert_eq!((&p["new_line"], &p["old_line"], &p["old_path"], &p["start_sha"]), (&json!(5), &Value::Null, &json!("a.txt"), &json!("s")));
        assert!(r["body"].as_str().unwrap().contains("```suggestion:-1+0\n4\n5\n```"));
        assert!(w.read("note")["body"].as_str().unwrap().contains("`refused.txt`, line 1"));
    }

    #[test]
    fn elsewhere_the_sites_page_opens_it() {
        let w = World::at("page", "https://git.example.org/you/shop.git");
        let site = |w: &World| setup(&w.repo, &w.tools).unwrap();
        fs::write(w.dir.join("signed-out"), "").unwrap();
        let s = site(&w);
        assert_eq!((s.forge, s.ready, s.default_base.as_str()), (Forge::Other, false, "main"));
        w.write("a.txt", "one\n");
        let hook = w.dir.join("remote.git/hooks/post-receive");
        fs::create_dir_all(hook.parent().unwrap()).unwrap();
        script(&hook, "echo 'Create a pull request:' >&2; echo '  https://git.example.org/you/shop/compare/main...x' >&2");
        let out = open(&w.repo, &w.tools, &w.draft(new("x"), &["a.txt"]), &StopSignal::new()).unwrap();
        assert_eq!(out, PullRequestOutcome::OnPage { branch: "x".into(), url: Some("https://git.example.org/you/shop/compare/main...x".into()) });

        // GitHub without a login there.
        let w = World::new("page-github");
        fs::write(w.dir.join("signed-out"), "").unwrap();
        assert!(!site(&w).ready);
        w.write("a.txt", "one\n");
        let out = open(&w.repo, &w.tools, &w.draft(new("x/y"), &["a.txt"]), &StopSignal::new()).unwrap();
        let page = "https://github.com/you/shop/compare/main...x%2Fy?expand=1&title=Better%20a&body=Why";
        assert_eq!(out, PullRequestOutcome::OnPage { branch: "x/y".into(), url: Some(page.into()) });
    }

    #[test]
    fn a_pull_request_is_closed() {
        let w = World::new("close");
        Site::of(&w.work, &w.tools).unwrap().close(7).unwrap();
        assert_eq!(w.read("closed"), json!({ "state": "closed" }));
        assert!(fs::read_to_string(w.dir.join("calls")).unwrap().contains("--method PATCH repos/you/shop/pulls/7"));
    }
}
