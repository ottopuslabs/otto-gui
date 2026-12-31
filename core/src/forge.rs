//! The site a repository is on, and the pull requests there. GitHub and GitLab are asked through the
//! user's own `gh` and `glab`: their login is used and Otto never sees a token. Anywhere else, or
//! without those, the pull request is opened on the site's own page.

use std::{
    path::{Path, PathBuf},
    process::Command,
    thread::sleep,
    time::Duration,
};

use serde_json::{Value, json};

use crate::{
    CoreError, ai,
    branches::remotes,
    ops::git,
    process::{self, Ended, StopSignal},
    pull_request::PullRequest,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum Forge {
    GitHub,
    GitLab,
    Other,
}

/// Where `gh` and `glab` are, if they are installed.
pub(crate) struct Tools {
    pub gh: Option<PathBuf>,
    pub glab: Option<PathBuf>,
}

impl Tools {
    pub fn find() -> Self {
        Self { gh: ai::find("gh"), glab: ai::find("glab") }
    }
}

/// A command line tool of a site, run in the repository.
struct Cli {
    bin: PathBuf,
    dir: PathBuf,
}

impl Cli {
    fn run(&self, args: &[&str], stdin: &str) -> Result<String, CoreError> {
        let mut cmd = Command::new(&self.bin);
        cmd.args(args)
            .current_dir(&self.dir)
            .env("PATH", ai::user_path())
            .env("GH_PROMPT_DISABLED", "1")
            .env("GH_NO_UPDATE_NOTIFIER", "1")
            .env("GLAB_CHECK_UPDATE", "false")
            .env("NO_PROMPT", "1")
            .env("NO_COLOR", "1");
        // Never stopped halfway: nobody would know whether the site did it.
        let out = match process::run(&mut cmd, stdin, Some(Duration::from_secs(120)), &StopSignal::new()) {
            Ok(Ended::Done(out)) => out,
            Ok(_) => return Err(CoreError::Git { msg: format!("{} didn't answer", self.bin.display()) }),
            Err(e) => return Err(CoreError::Git { msg: format!("{}: {e}", self.bin.display()) }),
        };
        if out.status.success() {
            return Ok(String::from_utf8_lossy(&out.stdout).into_owned());
        }
        // `api` prints the site's reasons on stdout.
        let (err, more) = (String::from_utf8_lossy(&out.stderr), String::from_utf8_lossy(&out.stdout));
        Err(CoreError::Git { msg: format!("{}\n{}", err.trim(), more.trim()).trim().to_string() })
    }

    fn json(&self, args: &[&str], stdin: &str) -> Result<Value, CoreError> {
        serde_json::from_str(&self.run(args, stdin)?).map_err(CoreError::git)
    }
}

/// Host and path of a remote's address; no host for a folder on this computer.
fn address(url: &str) -> Option<(String, String)> {
    let (scheme, rest) = match url.split_once("://") {
        Some((s, r)) => (s, r),
        None => ("", url),
    };
    if scheme == "file" || rest.starts_with(['/', '.', '~']) {
        return None;
    }
    let (host, path) = if scheme.is_empty() { rest.split_once(':')? } else { rest.split_once('/')? };
    let host = host.rsplit_once('@').map_or(host, |(_, h)| h);
    // The port of an SSH address is not the site's.
    let host = if scheme.starts_with("http") { host } else { host.split(':').next()? }.to_lowercase();
    let host = match host.as_str() {
        "ssh.github.com" => "github.com".into(),
        "altssh.gitlab.com" => "gitlab.com".into(),
        "altssh.bitbucket.org" => "bitbucket.org".into(),
        // An alias from ~/.ssh/config, for a second account.
        h => ["github.com", "gitlab.com"].into_iter().find(|s| h.strip_prefix(s).is_some_and(|r| r.starts_with('-'))).map_or(host.clone(), String::from),
    };
    let path = path.trim_matches('/');
    let path = path.strip_suffix(".git").unwrap_or(path);
    (!host.is_empty() && !path.is_empty()).then(|| (host, path.to_string()))
}

fn encoded(text: &str) -> String {
    text.bytes()
        .map(|b| if b.is_ascii_alphanumeric() || b"-_.~".contains(&b) { (b as char).to_string() } else { format!("%{b:02X}") })
        .collect()
}

/// The address a site offers for a new pull request in what it says about a push.
fn offered(push: &str) -> Option<String> {
    push.lines()
        .filter_map(|l| l.trim().strip_prefix("remote:"))
        .flat_map(str::split_whitespace)
        .find(|w| (w.starts_with("https://") || w.starts_with("http://")) && ["pull", "merge", "compare"].iter().any(|k| w.contains(k)))
        .map(String::from)
}

pub(crate) struct Site {
    pub remote: String,
    pub forge: Forge,
    /// As the user knows it: "owner/name", or the address when it is no site.
    pub name: String,
    at: Option<(String, String)>,
    /// The tool, when it is installed and signed in.
    cli: Option<Cli>,
}

impl Site {
    /// What is known here of a branch on the site.
    pub fn tracking(&self, branch: &str) -> String {
        format!("refs/remotes/{}/{branch}", self.remote)
    }

    /// The site of the remote pull requests go to: "origin", or the only one.
    pub fn of(dir: &Path, tools: &Tools) -> Result<Self, CoreError> {
        let all = remotes(dir)?;
        let remote = match &all[..] {
            [] => return Err(CoreError::coded("no_remote", &[], "This repository has no remote to push to")),
            [only] => only.clone(),
            _ => "origin".to_string(),
        };
        let url = git(dir, &["config", "--get", &format!("remote.{remote}.url")], &[1])?.trim().to_string();
        let at = address(&url);
        let signed_in = |bin: &Option<PathBuf>, host: &str| {
            let cli = Cli { bin: bin.clone()?, dir: dir.to_path_buf() };
            cli.run(&["auth", "status", "--hostname", host], "").ok().map(|_| cli)
        };
        let (forge, cli) = match at.as_ref().map(|(h, _)| h.as_str()) {
            None => (Forge::Other, None),
            Some("github.com") => (Forge::GitHub, signed_in(&tools.gh, "github.com")),
            Some("gitlab.com") => (Forge::GitLab, signed_in(&tools.glab, "gitlab.com")),
            Some("bitbucket.org" | "codeberg.org") => (Forge::Other, None),
            // A company's own: whichever tool is signed in there tells what it is.
            Some(host) => match signed_in(&tools.glab, host) {
                Some(cli) => (Forge::GitLab, Some(cli)),
                None => match signed_in(&tools.gh, host) {
                    Some(cli) => (Forge::GitHub, Some(cli)),
                    None if host.contains("gitlab") => (Forge::GitLab, None),
                    None => (Forge::Other, None),
                },
            },
        };
        let name = at.as_ref().map_or(url, |(host, path)| if host == "github.com" { path.clone() } else { format!("{host}/{path}") });
        Ok(Self { remote, forge, name, at, cli })
    }

    /// Whether Otto can open pull requests and comment there; else its page has to do.
    pub fn ready(&self) -> bool {
        self.cli.is_some()
    }

    fn cli(&self) -> Result<&Cli, CoreError> {
        self.cli.as_ref().ok_or_else(|| CoreError::Git { msg: format!("No command line tool is signed in to {}", self.name) })
    }

    /// Host and path.
    pub fn at(&self) -> (&str, &str) {
        self.at.as_ref().map_or(("", ""), |(h, p)| (h, p))
    }

    /// Calls the site's REST API; `path` starts after the repository.
    pub fn api(&self, method: &str, path: &str, body: Option<Value>) -> Result<Value, CoreError> {
        let (host, name) = self.at();
        let path = match self.forge {
            Forge::GitLab => format!("projects/{}{path}", encoded(name)),
            _ => format!("repos/{name}{path}"),
        };
        let mut args = vec!["api", "--hostname", host, "--method", method, &path];
        if body.is_some() {
            args.extend(["--header", "Content-Type: application/json", "--input", "-"]);
        }
        self.cli()?.json(&args, &body.map_or(String::new(), |b| b.to_string()))
    }

    /// GitHub tells which threads are resolved only here.
    pub fn graphql(&self, request: Value) -> Result<Value, CoreError> {
        let args = ["api", "--hostname", self.at().0, "--method", "POST", "graphql", "--header", "Content-Type: application/json", "--input", "-"];
        self.cli()?.json(&args, &request.to_string())
    }

    /// Who is signed in, on GitLab.
    pub fn user(&self) -> Result<Value, CoreError> {
        self.cli()?.json(&["api", "--hostname", self.at().0, "--method", "GET", "user"], "")
    }

    pub fn default_base(&self) -> Result<String, CoreError> {
        Ok(self.api("GET", "", None)?["default_branch"].as_str().unwrap_or("main").to_string())
    }

    fn pull_request(&self, v: &Value, branch: &str, head: &str) -> Option<PullRequest> {
        let (number, url, base) = match self.forge {
            Forge::GitLab => (&v["iid"], &v["web_url"], &v["target_branch"]),
            _ => (&v["number"], &v["html_url"], &v["base"]["ref"]),
        };
        let author = if self.forge == Forge::GitLab { &v["author"]["username"] } else { &v["user"]["login"] };
        Some(PullRequest {
            number: number.as_u64()? as u32,
            url: url.as_str()?.into(),
            base: base.as_str()?.into(),
            branch: branch.into(),
            head: head.into(),
            title: v["title"].as_str().unwrap_or("").into(),
            author: author.as_str().unwrap_or("").into(),
        })
    }

    /// The open pull request of `branch`. A fork may have a branch of the same name: that isn't it.
    pub fn open_for(&self, branch: &str, head: &str) -> Result<Option<PullRequest>, CoreError> {
        let list = match self.forge {
            Forge::GitLab => self.api("GET", &format!("/merge_requests?state=opened&source_branch={}", encoded(branch)), None)?,
            _ => {
                let owner = self.at().1.split('/').next().unwrap_or("");
                self.api("GET", &format!("/pulls?state=open&head={}:{}", encoded(owner), encoded(branch)), None)?
            }
        };
        let ours = |v: &&Value| match self.forge {
            Forge::GitLab => v["source_project_id"] == v["target_project_id"],
            _ => v["head"]["repo"]["id"] == v["base"]["repo"]["id"],
        };
        Ok(list.as_array().into_iter().flatten().find(ours).and_then(|v| self.pull_request(v, branch, head)))
    }

    /// GitLab knows a draft by its title.
    pub fn titled(&self, title: &str, draft: bool) -> String {
        let marked = title.get(..6).is_some_and(|t| t.eq_ignore_ascii_case("draft:"));
        if draft && self.forge == Forge::GitLab && !marked { format!("Draft: {title}") } else { title.into() }
    }

    pub fn create(&self, branch: &str, base: &str, head: &str, title: &str, body: &str, draft: bool) -> Result<PullRequest, CoreError> {
        let made = match self.forge {
            Forge::GitLab => self.api("POST", "/merge_requests", Some(json!({ "source_branch": branch, "target_branch": base, "title": title, "description": body })))?,
            _ => self.api("POST", "/pulls", Some(json!({ "head": branch, "base": base, "title": title, "body": body, "draft": draft })))?,
        };
        self.pull_request(&made, branch, head).ok_or_else(|| CoreError::Git { msg: made.to_string() })
    }

    pub fn close(&self, number: u32) -> Result<(), CoreError> {
        match self.forge {
            Forge::GitLab => self.api("PUT", &format!("/merge_requests/{number}"), Some(json!({ "state_event": "close" }))),
            _ => self.api("PATCH", &format!("/pulls/{number}"), Some(json!({ "state": "closed" }))),
        }
        .map(drop)
    }

    /// The site's page for a new pull request from `branch`; `push` is what the site said about the push.
    pub fn page(&self, branch: &str, base: &str, title: &str, body: &str, push: &str) -> Option<String> {
        let (host, name) = self.at();
        // Sites refuse very long addresses.
        let body = Some(encoded(body)).filter(|b| b.len() < 4000).unwrap_or_default();
        match self.forge {
            Forge::GitHub => {
                Some(format!("https://{host}/{name}/compare/{}...{}?expand=1&title={}&body={body}", encoded(base), encoded(branch), encoded(title)))
            }
            Forge::GitLab => {
                let field = |f: &str, v: &str| format!("merge_request%5B{f}%5D={v}");
                let fields = [field("source_branch", &encoded(branch)), field("target_branch", &encoded(base)), field("title", &encoded(title)), field("description", &body)];
                Some(format!("https://{host}/{name}/-/merge_requests/new?{}", fields.join("&")))
            }
            // An SSH alias has no page.
            Forge::Other => offered(push).or_else(|| host.contains('.').then(|| format!("https://{host}/{name}"))),
        }
    }

    /// Writes `notes` on their lines and `summary` below, which gets those whose line the site refuses.
    /// Returns how many it got.
    pub fn review(&self, pr: &PullRequest, notes: &[Note], summary: impl Fn(&[&Note]) -> String, stop: &StopSignal) -> Result<u32, CoreError> {
        match self.forge {
            Forge::GitLab => self.discuss(pr, notes, summary, stop),
            _ => self.review_at_once(pr, notes, summary),
        }
    }

    fn review_at_once(&self, pr: &PullRequest, notes: &[Note], summary: impl Fn(&[&Note]) -> String) -> Result<u32, CoreError> {
        let (placed, rest): (Vec<&Note>, Vec<&Note>) = notes.iter().partition(|n| n.spot.is_some());
        let send = |body: String, on_lines: &[&Note]| {
            let comments: Vec<Value> = on_lines
                .iter()
                .filter_map(|n| {
                    let s = n.spot.as_ref()?;
                    let side = if s.removed { "LEFT" } else { "RIGHT" };
                    let mut out = json!({ "path": n.path, "line": s.line, "side": side, "body": n.text(Some("suggestion")) });
                    if s.start < s.line {
                        out["start_line"] = s.start.into();
                        out["start_side"] = side.into();
                    }
                    Some(out)
                })
                .collect();
            let review = json!({ "commit_id": pr.head, "event": "COMMENT", "body": body, "comments": comments });
            self.api("POST", &format!("/pulls/{}/reviews", pr.number), Some(review))
        };
        match send(summary(&rest), &placed) {
            Ok(_) => Ok(rest.len() as u32),
            // GitHub refuses the whole review for one line it doesn't find: then all of it goes in the text.
            Err(e) if !placed.is_empty() && e.to_string().contains("HTTP 422") => {
                send(summary(&notes.iter().collect::<Vec<_>>()), &[])?;
                Ok(notes.len() as u32)
            }
            Err(e) => Err(e),
        }
    }

    fn discuss(&self, pr: &PullRequest, notes: &[Note], summary: impl Fn(&[&Note]) -> String, stop: &StopSignal) -> Result<u32, CoreError> {
        let path = format!("/merge_requests/{}", pr.number);
        // GitLab works out the diff after it has answered; comments on lines need it.
        let mut refs = Value::Null;
        if notes.iter().any(|n| n.spot.is_some()) {
            for wait in [0, 1, 1, 2, 3, 5] {
                sleep(Duration::from_secs(wait));
                stop.check()?;
                refs = self.api("GET", &path, None)?["diff_refs"].take();
                if refs["head_sha"] == pr.head.as_str() {
                    break;
                }
                refs = Value::Null;
            }
        }
        let (mut rest, mut posted) = (Vec::new(), 0);
        for n in notes {
            let Some(s) = n.spot.as_ref().filter(|_| !refs.is_null()) else {
                rest.push(n);
                continue;
            };
            stop.check()?;
            let mut position = json!({
                "position_type": "text", "base_sha": refs["base_sha"], "start_sha": refs["start_sha"], "head_sha": refs["head_sha"],
                "new_path": n.path, "old_path": n.old_path.as_ref().unwrap_or(&n.path),
            });
            position[if s.removed { "old_line" } else { "new_line" }] = s.line.into();
            let body = n.text(Some(&format!("suggestion:-{}+0", s.line - s.start)));
            match self.api("POST", &format!("{path}/discussions"), Some(json!({ "body": body, "position": position }))) {
                Ok(_) => posted += 1,
                // A line it doesn't take. Any other failure at the start would be everyone's.
                Err(e) if posted > 0 || e.to_string().contains("400") => rest.push(n),
                Err(e) => return Err(e),
            }
        }
        self.api("POST", &format!("{path}/notes"), Some(json!({ "body": summary(&rest) })))?;
        Ok(rest.len() as u32)
    }
}

/// The lines of a pull request that a comment is on.
pub(crate) struct Spot {
    pub removed: bool,
    pub start: u32,
    pub line: u32,
    /// The site can put the suggested code in their place.
    pub applies: bool,
}

/// A comment as it is posted.
pub(crate) struct Note {
    pub path: String,
    pub old_path: Option<String>,
    /// Line number in the review, for when there is no spot.
    pub line: u32,
    pub words: String,
    pub code: Option<String>,
    pub spot: Option<Spot>,
}

impl Note {
    /// `applying` is the kind of code block that the site offers to apply.
    pub fn text(&self, applying: Option<&str>) -> String {
        let kind = applying.filter(|_| self.spot.as_ref().is_some_and(|s| s.applies)).unwrap_or("");
        self.code.as_ref().map_or(self.words.clone(), |code| format!("{}\n\n{}", self.words, fenced(kind, code)))
    }
}

/// A code block, with a fence longer than any in the code.
fn fenced(kind: &str, code: &str) -> String {
    let longest = code.split(|c| c != '`').map(str::len).max().unwrap_or(0);
    let fence = "`".repeat(longest.max(2) + 1);
    format!("{fence}{kind}\n{code}\n{fence}")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn addresses() {
        for (url, at) in [
            ("https://github.com/you/shop.git", Some(("github.com", "you/shop"))),
            ("https://user@github.com/you/shop/", Some(("github.com", "you/shop"))),
            ("git@github.com:you/shop.git", Some(("github.com", "you/shop"))),
            ("git@github.com-work:you/shop", Some(("github.com", "you/shop"))),
            ("ssh://git@ssh.github.com:443/you/shop.git", Some(("github.com", "you/shop"))),
            ("https://gitlab.com/group/sub/shop.git", Some(("gitlab.com", "group/sub/shop"))),
            ("https://git.example.org:8443/you/shop.git", Some(("git.example.org:8443", "you/shop"))),
            ("ssh://git@git.example.org:2222/you/shop.git", Some(("git.example.org", "you/shop"))),
            ("https://github.com.example.org/you/shop.git", Some(("github.com.example.org", "you/shop"))),
            ("/Users/me/shop", None),
            ("../shop.git", None),
            ("file:///Users/me/shop", None),
        ] {
            assert_eq!(address(url), at.map(|(h, p)| (h.into(), p.into())), "{url}");
        }
    }

    #[test]
    fn the_page_a_push_offers() {
        let push = "remote: \nremote: Create a new pull request for 'x':        \nremote:   https://codeberg.org/you/shop/compare/main...x        \nremote: \nTo codeberg.org:you/shop.git";
        assert_eq!(offered(push).as_deref(), Some("https://codeberg.org/you/shop/compare/main...x"));
        assert_eq!(offered("remote: See https://example.org/news\nTo https://example.org/merge.git"), None);
    }
}
