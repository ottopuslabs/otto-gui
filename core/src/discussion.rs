//! What people wrote on the checked-out branch's pull request, and answers to it.

use std::{collections::HashMap, path::Path};

use serde_json::{Value, json};

use crate::{
    CoreError, RepoHandle,
    checkpoint::branch as head_ref,
    diff::FileDiff,
    forge::{Forge, Site, Tools},
    history::{FileChange, changes_between, file_diff_between},
    ops::git,
    process::StopSignal,
    pull_request::{PullRequest, fetch, head},
    review::{self, CommentPlace, ReviewComment, Severity, merge_base},
};

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum Verdict {
    Approved,
    ChangesRequested,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullRequestNote {
    pub author: String,
    /// Markdown, as written. Empty for a verdict without words.
    pub body: String,
    /// ISO 8601.
    pub time: String,
    pub url: String,
    pub verdict: Option<Verdict>,
}

/// How well a thread's line is known in the changes here.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum LinePlace {
    /// `line` is its number here.
    Exact,
    /// `line` is its number in a commit that isn't here.
    Near,
    /// It was changed or deleted since; `line` is its number from then.
    Gone,
}

/// The line a thread is about.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ThreadLine {
    pub path: String,
    /// None for a thread about the whole file.
    pub line: Option<u32>,
    pub removed: bool,
    /// The line's text when it was written, if it is known: the file may have changed since.
    pub code: Option<String>,
    pub place: LinePlace,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PullRequestThread {
    pub id: String,
    /// None for the conversation about all of it.
    pub at: Option<ThreadLine>,
    pub resolved: bool,
    /// Who resolved it, if the site tells.
    pub resolved_by: Option<String>,
    /// What `settle_thread` takes to resolve it, or to reopen it when it is resolved. None when the user can't,
    /// or when it is nothing to resolve.
    pub settles: Option<String>,
    /// Answers go under it. Without, they are new comments on the pull request.
    pub threaded: bool,
    /// Oldest first, never empty.
    pub notes: Vec<PullRequestNote>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct Discussion {
    pub pull_request: PullRequest,
    /// The user's name on the site, as in the notes.
    pub me: String,
    /// By time of their first note.
    pub threads: Vec<PullRequestThread>,
    /// There is more than was read.
    pub cut: bool,
}

const QUERY: &str = "\
query($owner: String!, $name: String!, $number: Int!) { viewer { login } repository(owner: $owner, name: $name) { pullRequest(number: $number) {
  comments(last: 100) { pageInfo { hasPreviousPage } nodes { databaseId author { login } body createdAt url } }
  reviews(last: 100) { pageInfo { hasPreviousPage } nodes { databaseId author { login } body createdAt url state } }
  headRefOid
  reviewThreads(last: 100) { pageInfo { hasPreviousPage } nodes { id isResolved viewerCanResolve viewerCanUnresolve resolvedBy { login } path line originalLine diffSide
    comments(first: 50) { pageInfo { hasNextPage } nodes { databaseId author { login } body createdAt url state diffHunk originalCommit { oid } } } } }
} } }";

const RESOLVE: &str = "mutation($id: ID!) { resolveReviewThread(input: { threadId: $id }) { thread { isResolved } } }";
const REOPEN: &str = "mutation($id: ID!) { unresolveReviewThread(input: { threadId: $id }) { thread { isResolved } } }";

/// GitLab's pages of 100 that are read at most.
const PAGES: u32 = 5;

fn text(v: &Value) -> String {
    v.as_str().unwrap_or("").to_string()
}

fn nodes(v: &Value) -> impl Iterator<Item = &Value> {
    v["nodes"].as_array().into_iter().flatten()
}

/// Follows lines of a file from one commit to another. A diff is read once for all of its lines.
struct Lines<'a> {
    dir: &'a Path,
    /// Hunks by commits and path: start and length before, length after. None when git can't tell.
    diffs: HashMap<[String; 3], Option<Vec<[u32; 3]>>>,
}

impl<'a> Lines<'a> {
    fn new(dir: &'a Path) -> Self {
        Self { dir, diffs: HashMap::new() }
    }

    /// The number line `n` of `path` has in `to`, or None when it was changed or deleted. The outer None: a commit isn't here.
    fn follow(&mut self, from: &str, to: &str, path: &str, n: u32) -> Option<Option<u32>> {
        if from == to {
            return Some(Some(n));
        }
        let dir = self.dir;
        let hunks = self.diffs.entry([from, to, path].map(String::from)).or_insert_with(|| {
            let out = git(dir, &["diff", "-U0", "--no-ext-diff", "--no-textconv", "--no-renames", from, to, "--", path], &[]).ok()?;
            let range = |r: &str| {
                let (start, len) = r[1..].split_once(',').unwrap_or((&r[1..], "1"));
                Some((start.parse().ok()?, len.parse().ok()?))
            };
            let hunk = |l: &str| {
                let mut parts = l.split(' ').skip(1);
                let ((start, len), (_, new)) = (range(parts.next()?)?, range(parts.next()?)?);
                Some([start, len, new])
            };
            out.lines().filter(|l| l.starts_with("@@ ")).map(hunk).collect()
        });
        let mut shift = 0i64;
        for &[start, len, new] in hunks.as_ref()? {
            // Lines that were only added come after `start`.
            if n < start + u32::from(len == 0) {
                break;
            }
            if n < start + len {
                return Some(None);
            }
            shift += i64::from(new) - i64::from(len);
        }
        Some(u32::try_from(i64::from(n) + shift).ok())
    }

    /// Brings a thread's line from commit `from` to commit `to`, in which the file is called `path`.
    fn bring(&mut self, at: &mut ThreadLine, from: Option<&str>, to: &str, path: &str) {
        let Some((n, from)) = at.line.zip(from.filter(|f| is_id(f))) else { return };
        match self.follow(from, to, path, n) {
            Some(Some(now)) => (at.line, at.place) = (Some(now), LinePlace::Exact),
            Some(None) => at.place = LinePlace::Gone,
            None => {} // its text has to do
        }
    }
}

/// What a site's reading gives: the user's name there, the threads, and whether there are more.
type Read = (String, Vec<PullRequestThread>, bool);

/// The commit a branch started from when it was at `head`. None when git can't tell.
fn start_of(dir: &Path, base: &str, head: &str) -> Option<String> {
    git(dir, &["merge-base", base, head], &[]).ok().map(|s| s.trim().to_string())
}

fn is_id(rev: &str) -> bool {
    !rev.is_empty() && rev.bytes().all(|b| b.is_ascii_hexdigit())
}

fn on_github(site: &Site, dir: &Path, pr: &PullRequest) -> Result<Read, CoreError> {
    let (_, path) = site.at();
    let (owner, name) = path.split_once('/').unwrap_or((path, ""));
    let answer = site.graphql(json!({ "query": QUERY, "variables": { "owner": owner, "name": name, "number": pr.number } }))?;
    let mut lines = Lines::new(dir);
    let (head, base) = (pr.head.as_str(), site.tracking(&pr.base));
    let me = text(&answer["data"]["viewer"]["login"]);
    let pr = &answer["data"]["repository"]["pullRequest"];
    if pr.is_null() {
        return Err(CoreError::Git { msg: answer.to_string() });
    }
    let note = |v: &Value| PullRequestNote {
        // A deleted account has none.
        author: v["author"]["login"].as_str().unwrap_or("ghost").into(),
        body: text(&v["body"]),
        time: text(&v["createdAt"]),
        url: text(&v["url"]),
        verdict: match v["state"].as_str() {
            Some("APPROVED") => Some(Verdict::Approved),
            Some("CHANGES_REQUESTED") => Some(Verdict::ChangesRequested),
            _ => None,
        },
    };
    let mut out = Vec::new();
    // What isn't sent yet is the user's own draft on the site.
    let sent = |v: &&Value| v["state"] != "PENDING";
    for v in nodes(&pr["comments"]).chain(nodes(&pr["reviews"])).filter(sent) {
        let note = note(v);
        if !note.body.trim().is_empty() || note.verdict.is_some() {
            out.push(PullRequestThread { id: note.url.clone(), at: None, resolved: false, resolved_by: None, settles: None, threaded: false, notes: vec![note] });
        }
    }
    for t in nodes(&pr["reviewThreads"]) {
        let notes: Vec<&Value> = nodes(&t["comments"]).filter(sent).collect();
        let Some(first) = notes.first() else { continue };
        let line = t["line"].as_u64().or(t["originalLine"].as_u64()).map(|n| n as u32);
        let mut at = ThreadLine {
            path: text(&t["path"]),
            line,
            removed: t["diffSide"] == "LEFT",
            // The hunk ends at the line; the first character is its mark.
            code: line.and(first["diffHunk"].as_str()).and_then(|h| h.lines().last()).filter(|l| !l.starts_with("@@")).map(|l| l.chars().skip(1).collect()),
            place: LinePlace::Near,
        };
        // GitHub has no number for a line that is gone from the pull request, only the one from then.
        let then = if t["line"].is_null() { &first["originalCommit"]["oid"] } else { &pr["headRefOid"] }.as_str().filter(|c| is_id(c));
        let path = at.path.clone();
        if !at.removed {
            lines.bring(&mut at, then, head, &path);
        } else if let Some((then, now)) = then.and_then(|c| start_of(dir, &base, c)).zip(start_of(dir, &base, head)) {
            // Counted in the commit the pull request started from.
            lines.bring(&mut at, Some(&then), &now, &path);
        }
        let resolved = t["isResolved"] == true;
        let can = t[if resolved { "viewerCanUnresolve" } else { "viewerCanResolve" }] == true;
        out.push(PullRequestThread {
            id: first["databaseId"].to_string(),
            at: Some(at),
            resolved,
            resolved_by: t["resolvedBy"]["login"].as_str().filter(|_| resolved).map(String::from),
            settles: t["id"].as_str().filter(|_| can).map(String::from),
            threaded: true,
            notes: notes.into_iter().map(note).collect(),
        });
    }
    let cut = ["comments", "reviews", "reviewThreads"].iter().any(|k| pr[k]["pageInfo"]["hasPreviousPage"] == true)
        || nodes(&pr["reviewThreads"]).any(|t| t["comments"]["pageInfo"]["hasNextPage"] == true);
    Ok((me, out, cut))
}

fn on_gitlab(site: &Site, dir: &Path, pr: &PullRequest) -> Result<Read, CoreError> {
    let (mut out, mut cut) = (Vec::new(), false);
    // Files as they were when commented on, each read once.
    let mut files: HashMap<String, Option<String>> = HashMap::new();
    let mut lines = Lines::new(dir);
    let start = start_of(dir, &site.tracking(&pr.base), &pr.head);
    let me = text(&site.user()?["username"]);
    for page in 1..=PAGES {
        let answer = site.api("GET", &format!("/merge_requests/{}/discussions?per_page=100&page={page}", pr.number), None)?;
        let list = answer.as_array().ok_or_else(|| CoreError::Git { msg: answer.to_string() })?;
        for d in list {
            // "added 2 commits" and the like.
            let notes: Vec<&Value> = d["notes"].as_array().into_iter().flatten().filter(|n| n["system"] != true).collect();
            let Some(first) = notes.first() else { continue };
            let p = &first["position"];
            let at = p.is_object().then(|| {
                let removed = p["new_line"].is_null() && !p["old_line"].is_null();
                let (path, line, rev) = if removed { (&p["old_path"], &p["old_line"], &p["base_sha"]) } else { (&p["new_path"], &p["new_line"], &p["head_sha"]) };
                let line = line.as_u64().map(|n| n as u32);
                let code = line.zip(rev.as_str().filter(|r| is_id(r))).and_then(|(n, rev)| {
                    let object = format!("{rev}:{}", path.as_str()?);
                    let file = files.entry(object).or_insert_with_key(|o| git(dir, &["cat-file", "blob", o], &[]).ok());
                    file.as_ref()?.lines().nth((n as usize).checked_sub(1)?).map(String::from)
                });
                let mut at = ThreadLine { path: text(&p["new_path"]), line, removed, code, place: LinePlace::Near };
                if let Some(to) = if removed { start.as_deref() } else { Some(pr.head.as_str()) } {
                    lines.bring(&mut at, rev.as_str(), to, path.as_str().unwrap_or_default());
                }
                at
            });
            let resolvable = || notes.iter().filter(|n| n["resolvable"] == true);
            let settles = resolvable().count() > 0;
            let resolved = settles && resolvable().all(|n| n["resolved"] == true);
            out.push(PullRequestThread {
                id: text(&d["id"]),
                at,
                resolved,
                resolved_by: resolvable().next_back().and_then(|n| n["resolved_by"]["username"].as_str()).filter(|_| resolved).map(String::from),
                settles: settles.then(|| text(&d["id"])),
                threaded: true,
                notes: notes
                    .iter()
                    .map(|n| PullRequestNote {
                        author: text(&n["author"]["username"]),
                        body: text(&n["body"]),
                        time: text(&n["created_at"]),
                        url: format!("{}#note_{}", pr.url, n["id"]),
                        verdict: None,
                    })
                    .collect(),
            });
        }
        if list.len() < 100 {
            break;
        }
        cut = page == PAGES;
    }
    Ok((me, out, cut))
}

pub(crate) fn read(repo: &RepoHandle, tools: &Tools) -> Result<Option<Discussion>, CoreError> {
    let dir = repo.workdir_path()?;
    let Some(branch) = head_ref(&dir)?.strip_prefix("refs/heads/").map(String::from) else { return Ok(None) };
    let site = match Site::of(&dir, tools) {
        Err(CoreError::Coded { code, .. }) if code == "no_remote" => return Ok(None),
        site => site?,
    };
    if !site.ready() {
        return Ok(None);
    }
    let Some(pull_request) = site.open_for(&branch, &head(&dir)?)? else { return Ok(None) };
    let (me, mut threads, cut) = match site.forge {
        Forge::GitLab => on_gitlab(&site, &dir, &pull_request)?,
        _ => on_github(&site, &dir, &pull_request)?,
    };
    threads.sort_by(|a, b| a.notes[0].time.cmp(&b.notes[0].time));
    Ok(Some(Discussion { pull_request, me, threads, cut }))
}

/// Resolves a thread, or reopens it. `thread` is its `settles`.
pub(crate) fn settle(site: &Site, number: u32, thread: &str, resolved: bool) -> Result<(), CoreError> {
    if site.forge == Forge::GitLab {
        // It goes into an address.
        if thread.is_empty() || !thread.bytes().all(|b| b.is_ascii_alphanumeric()) {
            return Err(CoreError::Git { msg: "Not a thread".into() });
        }
        return site.api("PUT", &format!("/merge_requests/{number}/discussions/{thread}"), Some(json!({ "resolved": resolved }))).map(drop);
    }
    let query = if resolved { RESOLVE } else { REOPEN };
    let now = site.graphql(json!({ "query": query, "variables": { "id": thread } }))?;
    // GraphQL can refuse with an answer that looks like success.
    let done = &now["data"][if resolved { "resolveReviewThread" } else { "unresolveReviewThread" }]["thread"]["isResolved"];
    if *done == resolved {
        return Ok(());
    }
    let why = now["errors"][0]["message"].as_str().map_or_else(|| now.to_string(), String::from);
    Err(CoreError::Git { msg: why })
}

pub(crate) fn answer(site: &Site, number: u32, thread: Option<&str>, body: &str) -> Result<(), CoreError> {
    if body.trim().is_empty() {
        return Err(CoreError::coded("reply_empty", &[], "Write something first"));
    }
    // It goes into an address.
    if thread.is_some_and(|t| t.is_empty() || !t.bytes().all(|b| b.is_ascii_alphanumeric())) {
        return Err(CoreError::Git { msg: "Not a thread".into() });
    }
    let path = match (site.forge, thread) {
        (Forge::GitLab, Some(t)) => format!("/merge_requests/{number}/discussions/{t}/notes"),
        (Forge::GitLab, None) => format!("/merge_requests/{number}/notes"),
        (_, Some(t)) => format!("/pulls/{number}/comments/{t}/replies"),
        (_, None) => format!("/issues/{number}/comments"),
    };
    site.api("POST", &path, Some(json!({ "body": body.trim() }))).map(drop)
}

/// A pull request as it is on the site, beside the checked-out branch's changes since a base: the site may be
/// behind or ahead of the branch here.
pub(crate) struct OnSite<'a> {
    dir: &'a Path,
    lines: Lines<'a>,
    here: String,
    /// The commit the branch here started from, and its files.
    was: String,
    files: Vec<FileChange>,
    /// The last commit on the site.
    pub head: String,
    from: String,
    files_there: Vec<FileChange>,
}

impl<'a> OnSite<'a> {
    pub fn read(dir: &'a Path, site: &Site, pr: &PullRequest, base: &str, stop: &StopSignal) -> Result<Self, CoreError> {
        for branch in [&pr.base, &pr.branch] {
            fetch(dir, &site.remote, branch, stop)?;
        }
        let here = head(dir)?;
        let head = git(dir, &["rev-parse", &site.tracking(&pr.branch)], &[])?.trim().to_string();
        let from = git(dir, &["merge-base", &site.tracking(&pr.base), &head], &[])?.trim().to_string();
        let was = merge_base(dir, base)?;
        let files = changes_between(dir, &was, &here)?;
        let files_there = changes_between(dir, &from, &head)?;
        Ok(Self { dir, lines: Lines::new(dir), here, was, files, head, from, files_there })
    }

    /// The file on the site and its diff there, when line `n` of `path` here is in it, and where.
    fn find(&mut self, path: &str, removed: bool, n: u32) -> Result<Option<(FileChange, FileDiff, CommentPlace)>, CoreError> {
        let Some(file) = self.files_there.iter().find(|f| f.path == path).cloned() else { return Ok(None) };
        // Many lines have the same text: only the commits tell which one this is there.
        let n = if removed {
            let old = |f: &FileChange| f.old_path.clone().unwrap_or_else(|| f.path.clone());
            let Some(name) = self.files.iter().find(|f| f.path == path).map(old).filter(|name| *name == old(&file)) else { return Ok(None) };
            self.lines.follow(&self.was, &self.from, &name, n)
        } else {
            self.lines.follow(&self.here, &self.head, path, n)
        };
        let diff = file_diff_between(self.dir, &self.from, &self.head, &file)?;
        let place = n.flatten().and_then(|n| review::place_number(&diff, n, removed));
        Ok(place.map(|p| (file, diff, p)))
    }

    /// The number a suggestion's line has on the site. None when it isn't in the pull request there.
    pub fn line_of(&mut self, c: &ReviewComment) -> Result<Option<u32>, CoreError> {
        // Commits made since the review may have moved it here.
        let Some(file) = self.files.iter().find(|f| f.path == c.path) else { return Ok(None) };
        let diff = file_diff_between(self.dir, &self.was, &self.here, file)?;
        let Some(at) = review::place(&diff, c) else { return Ok(None) };
        let line = &diff.hunks[at.hunk as usize].lines[at.line as usize];
        let Some(n) = (if c.removed { line.old_line } else { line.new_line }) else { return Ok(None) };
        Ok(self.find(&c.path, c.removed, n)?.and_then(|(_, diff, at)| {
            let line = &diff.hunks[at.hunk as usize].lines[at.line as usize];
            if c.removed { line.old_line } else { line.new_line }
        }))
    }
}

/// Comments on a line of what is on the site. `at` is a line of the checked-out branch's changes since `base`.
pub(crate) fn comment(dir: &Path, site: &Site, pr: &PullRequest, base: &str, at: &ThreadLine, body: &str) -> Result<(), CoreError> {
    if body.trim().is_empty() {
        return Err(CoreError::coded("reply_empty", &[], "Write something first"));
    }
    let mut there = OnSite::read(dir, site, pr, base, &StopSignal::new())?;
    let gone = || CoreError::coded("line_not_in_pr", &[], "This line isn't in the pull request on the site. If you changed it since, push first.");
    let (file, diff, place) = there.find(&at.path, at.removed, at.line.ok_or_else(gone)?)?.ok_or_else(gone)?;
    let head = &there.head;
    let line = &diff.hunks[place.hunk as usize].lines[place.line as usize];
    // The branch here may have moved on since the line was shown.
    if at.code.as_ref().is_some_and(|c| *c != line.text) {
        return Err(gone());
    }
    let body = body.trim();
    if site.forge != Forge::GitLab {
        let (n, side) = if at.removed { (line.old_line, "LEFT") } else { (line.new_line, "RIGHT") };
        let comment = json!({ "body": body, "commit_id": head, "path": at.path, "line": n, "side": side });
        return site.api("POST", &format!("/pulls/{}/comments", pr.number), Some(comment)).map(drop);
    }
    let path = format!("/merge_requests/{}", pr.number);
    let refs = site.api("GET", &path, None)?["diff_refs"].take();
    let mut position = json!({
        "position_type": "text", "base_sha": refs["base_sha"], "start_sha": refs["start_sha"], "head_sha": refs["head_sha"],
        "new_path": file.path, "old_path": file.old_path.as_ref().unwrap_or(&file.path),
    });
    // An unchanged line is named by both of its numbers.
    for (key, n) in [("old_line", line.old_line), ("new_line", line.new_line)] {
        if let Some(n) = n {
            position[key] = n.into();
        }
    }
    site.api("POST", &format!("{path}/discussions"), Some(json!({ "body": body, "position": position }))).map(drop)
}

fn locate(diff: &FileDiff, at: &ThreadLine) -> Option<CommentPlace> {
    let line = at.line.filter(|_| at.place != LinePlace::Gone)?;
    let Some(code) = &at.code else { return review::place_number(diff, line, at.removed) };
    if at.place == LinePlace::Exact {
        // The same text elsewhere is another line, also when this one isn't in the diff.
        return review::place_number(diff, line, at.removed).filter(|p| diff.hunks[p.hunk as usize].lines[p.line as usize].text == *code);
    }
    let comment = ReviewComment {
        path: at.path.clone(),
        line,
        removed: at.removed,
        code: code.clone(),
        severity: Severity::Low,
        loosens_test: false,
        title: String::new(),
        body: String::new(),
        suggestion: None,
        original: None,
    };
    review::place(diff, &comment)
}

/// Where each thread is in its file's diff: at its line, or at the nearest one with its text when the line's
/// number here isn't known. None when it isn't there.
#[uniffi::export]
pub fn place_threads(diff: FileDiff, threads: Vec<PullRequestThread>) -> Vec<Option<CommentPlace>> {
    threads.iter().map(|t| locate(&diff, t.at.as_ref()?)).collect()
}

#[uniffi::export]
impl RepoHandle {
    /// What was written on the checked-out branch's open pull request. None when it has none, or when Otto can't ask
    /// the site (see `PullRequestSetup.ready`).
    pub fn discussion(&self) -> Result<Option<Discussion>, CoreError> {
        read(self, &Tools::find())
    }

    /// Starts a thread on a line of the branch's changes since `base`, from the user's account.
    pub fn comment_on_line(&self, pr: PullRequest, base: String, at: ThreadLine, body: String) -> Result<(), CoreError> {
        let dir = self.workdir_path()?;
        comment(&dir, &Site::of(&dir, &Tools::find())?, &pr, &base, &at, &body)
    }

    /// Answers `thread`, or comments on the pull request itself, from the user's account.
    pub fn reply(&self, pr: PullRequest, thread: Option<String>, body: String) -> Result<(), CoreError> {
        answer(&Site::of(&self.workdir_path()?, &Tools::find())?, pr.number, thread.as_deref(), &body)
    }

    /// Resolves a thread of the pull request, or reopens it. `thread` is its `settles`.
    pub fn settle_thread(&self, pr: PullRequest, thread: String, resolved: bool) -> Result<(), CoreError> {
        settle(&Site::of(&self.workdir_path()?, &Tools::find())?, pr.number, &thread, resolved)
    }
}
