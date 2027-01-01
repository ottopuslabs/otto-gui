//! Commit-level actions from the history: reset, cherry-pick, taking one file's change from a
//! commit, plus the identity and remotes shown in the profile. Every change is undoable.

use std::path::Path;

use crate::{
    CoreError, RepoHandle,
    checkpoint::snapshot,
    conflicts::{OperationKind, conflicts_are_fine, head, none_in_progress, undo_start},
    ops::{git, git_write},
    write::argv,
};

/// What `reset` does with the changes between the old and the new tip.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ResetMode {
    /// Keep them staged.
    Soft,
    /// Keep them in the working tree, unstaged.
    Mixed,
    /// Drop them, and any uncommitted changes. A checkpoint is taken first.
    Hard,
    /// Drop them, but not uncommitted changes: git refuses when those are to the same files.
    Keep,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct Identity {
    pub name: String,
    pub email: String,
    /// True when this repository overrides the global name/email.
    pub local: bool,
    /// The name and email repositories without an override use.
    pub shared_name: String,
    pub shared_email: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct RemoteRow {
    pub name: String,
    pub url: String,
}

/// A commit about to be cherry-picked that somebody else wrote.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ForeignCommit {
    pub id: String,
    pub summary: String,
    pub author: String,
    pub email: String,
}

/// What a cherry-pick does with commits somebody else wrote.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, uniffi::Record)]
pub struct PickOptions {
    /// Their commits become yours, dated now. Off: they keep their author, as git does.
    pub take_over: bool,
    /// With `take_over`: name the original author in a Co-authored-by line.
    pub credit: bool,
    /// Add git's "(cherry picked from commit …)" line to every picked commit.
    pub note_source: bool,
}

/// `ids` by date, and by descent where that is the same: a rebase makes many commits in one second.
pub(crate) fn oldest_first(dir: &Path, ids: &[String]) -> Result<Vec<String>, CoreError> {
    let args: Vec<&str> = ["log", "--no-show-signature", "--no-walk=sorted", "--reverse", "--format=%ct %H"].into_iter().chain(ids.iter().map(String::as_str)).collect();
    let dated = git(dir, &args, &[])?;
    let mut sorted: Vec<(&str, &str)> = Vec::new();
    for (time, id) in dated.lines().filter_map(|l| l.split_once(' ')) {
        let younger = |(t, other): &(&str, &str)| *t == time && git(dir, &["merge-base", "--is-ancestor", id, other], &[]).is_ok();
        sorted.insert(sorted.iter().position(younger).unwrap_or(sorted.len()), (time, id));
    }
    Ok(sorted.into_iter().map(|(_, id)| id.to_string()).collect())
}

/// The empty tree: the "parent" of a root commit.
pub(crate) const EMPTY_TREE: &str = "4b825dc642cb6eb9a060e54bf8d69288fbee4904";

/// Undo for an operation that changes the index and the working tree: put the index back,
/// then the files under `paths` as checkpoint `cp` has them (removing ones it doesn't have).
pub(crate) fn tree_undo(dir: &Path, cp: &str, index: &str, paths: &[&str]) -> Result<Vec<Vec<String>>, CoreError> {
    let mut undo = vec![argv(&["read-tree", index])];
    let (mut present, mut absent) = (vec![], vec![]);
    for p in paths {
        let known = *p == "." || !git(dir, &["ls-tree", "--name-only", cp, "--", p], &[])?.trim().is_empty();
        if known { present.push(p.to_string()) } else { absent.push(p.to_string()) }
    }
    if !present.is_empty() {
        let mut restore = argv(&["restore", &format!("--source={cp}"), "--worktree", "--"]);
        restore.extend(present);
        undo.push(restore);
    }
    if !absent.is_empty() {
        // Out of the index again after read-tree, so they are untracked: clean removes them.
        let mut clean = argv(&["clean", "-f", "-q", "--"]);
        clean.extend(absent);
        undo.push(clean);
    }
    Ok(undo)
}

pub(crate) fn index_tree(dir: &Path) -> Result<String, CoreError> {
    git(dir, &["write-tree"], &[])
        .map(|t| t.trim().to_string())
        .map_err(|_| CoreError::coded("resolve_first", &[], "Resolve the conflicts first"))
}

/// Name and email out of git's `Name <email> seconds zone`.
fn split_ident(ident: &str) -> (&str, &str) {
    let (name, rest) = ident.split_once('<').unwrap_or((ident, ""));
    (name.trim(), rest.split_once('>').map_or("", |(email, _)| email))
}

/// The commits of `ids` whose author is neither by email (as written or by .mailmap) nor by name
/// the one new commits get here. Web edits on GitHub carry another email but the same name.
fn foreign(dir: &Path, ids: &[String]) -> Result<Vec<ForeignCommit>, CoreError> {
    if ids.is_empty() {
        return Ok(vec![]);
    }
    // Fails without a name and email; then every author is somebody else.
    let me = git(dir, &["var", "GIT_AUTHOR_IDENT"], &[]).unwrap_or_default();
    let (name, email) = split_ident(&me);
    let same = |a: &str, b: &str| !b.is_empty() && a.to_lowercase() == b.to_lowercase();
    let mut args = vec!["show", "-s", "--no-show-signature", "--format=%H%x00%an%x00%ae%x00%aE%x00%s"];
    args.extend(ids.iter().map(String::as_str));
    let mut found = vec![];
    for line in git(dir, &args, &[])?.lines() {
        let f: Vec<&str> = line.splitn(5, '\0').collect();
        let &[id, author, raw, mapped, summary] = f.as_slice() else { continue };
        if !same(author, name) && !same(raw, email) && !same(mapped, email) {
            found.push(ForeignCommit { id: id.into(), summary: summary.into(), author: author.into(), email: raw.into() });
        }
    }
    Ok(found)
}

/// A copy of commit `id` with the author and message the pick should end up with. Picking the copy
/// instead of the original needs nothing afterwards, so the choice survives conflicts, --continue in
/// a terminal and the commits still to come. Nothing refers to the copy; git collects it in time.
fn stand_in(dir: &Path, id: &str, other: Option<&ForeignCommit>, options: PickOptions) -> Result<String, CoreError> {
    let show = |format: &str| git(dir, &["show", "-s", "--no-show-signature", "--date=raw", &format!("--format={format}"), id], &[]);
    let mut message = show("%B")?.trim_end().to_string() + "\n";
    if let Some(o) = other.filter(|_| options.credit) {
        let trailer = format!("Co-authored-by: {} <{}>", o.author, o.email);
        let args = ["interpret-trailers", "--no-divider", "--if-exists", "addIfDifferent", "--trailer", &trailer];
        message = git_write(dir, &args, Some(&message))?;
    }
    if options.note_source {
        // Like git's own -x: the line joins the trailers when there are any.
        let trailers = git_write(dir, &["interpret-trailers", "--no-divider", "--parse"], Some(&message))?;
        if trailers.trim().is_empty() { message.push('\n') }
        message.push_str(&format!("(cherry picked from commit {id})\n"));
    }
    let author = if other.is_some() { git(dir, &["var", "GIT_AUTHOR_IDENT"], &[])? } else { show("%an <%ae> %ad")? };
    let committer = git(dir, &["var", "GIT_COMMITTER_IDENT"], &[])?;
    let mut commit = format!("tree {}\n", show("%T")?.trim());
    for parent in show("%P")?.split_whitespace() {
        commit.push_str(&format!("parent {parent}\n"));
    }
    commit.push_str(&format!("author {}\ncommitter {}\n\n{message}", author.trim(), committer.trim()));
    Ok(git_write(dir, &["hash-object", "-t", "commit", "-w", "--stdin"], Some(&commit))?.trim().to_string())
}

fn short(id: &str) -> &str {
    &id[..id.len().min(7)]
}

#[uniffi::export]
impl RepoHandle {
    /// Moves the current branch to `id`; `mode` says what happens to the changes in between.
    pub fn reset(&self, id: String, mode: ResetMode) -> Result<(), CoreError> {
        let git_dir = self.git_dir_path();
        let name = match mode { ResetMode::Soft => "Soft", ResetMode::Mixed => "Mixed", ResetMode::Hard => "Hard", ResetMode::Keep => "Keep" };
        self.mutate(&format!("{name} Reset to {}", short(&id)), |dir| {
            let before = head(dir)?;
            let index = index_tree(dir)?;
            let flag = match mode { ResetMode::Soft => "--soft", ResetMode::Mixed => "--mixed", ResetMode::Hard => "--hard", ResetMode::Keep => "--keep" };
            let undo = match mode {
                ResetMode::Soft => vec![argv(&["reset", "-q", "--soft", &before])],
                ResetMode::Mixed => vec![argv(&["reset", "-q", "--soft", &before]), argv(&["read-tree", &index])],
                ResetMode::Keep => vec![argv(&["reset", "-q", "--keep", &before]), argv(&["read-tree", &index])],
                ResetMode::Hard => {
                    let cp = snapshot(dir, &git_dir, "Before hard reset")?;
                    let mut undo = vec![argv(&["reset", "-q", "--hard", &before])];
                    undo.extend(tree_undo(dir, &cp, &index, &["."])?);
                    undo
                }
            };
            git_write(dir, &["reset", "-q", flag, &id], None)?;
            Ok(undo)
        })
    }

    /// Adds a commit that takes back what commit `id` did; of a merge, what it brought in. Conflicts stop
    /// it like merge().
    pub fn revert(&self, id: String) -> Result<(), CoreError> {
        let git_dir = self.git_dir_path();
        self.mutate(&format!("Revert {}", short(&id)), |dir| {
            let before = head(dir)?;
            none_in_progress(&git_dir)?;
            let merge = git(dir, &["rev-parse", "-q", "--verify", &format!("{id}^2")], &[1])?;
            let mut args = vec!["revert", "--no-edit"];
            if !merge.trim().is_empty() {
                args.extend(["-m", "1"]);
            }
            args.push(&id);
            conflicts_are_fine(dir, git_write(dir, &args, None))?;
            Ok(undo_start(&git_dir, OperationKind::Revert, &before))
        })
    }

    /// Applies `ids` on top of the current branch, oldest first whatever order they come in.
    /// Conflicts stop it like merge(); the banner continues or aborts.
    pub fn cherry_pick(&self, ids: Vec<String>) -> Result<(), CoreError> {
        self.cherry_pick_with(ids, PickOptions::default())
    }

    /// The commits of `ids` somebody else wrote: what to ask about before picking them.
    pub fn foreign_commits(&self, ids: Vec<String>) -> Result<Vec<ForeignCommit>, CoreError> {
        foreign(&self.workdir_path()?, &ids)
    }

    /// cherry_pick() with a say in what happens to other people's commits. Your own ones keep
    /// their author and date whatever is chosen.
    pub fn cherry_pick_with(&self, ids: Vec<String>, options: PickOptions) -> Result<(), CoreError> {
        if ids.is_empty() {
            return Ok(());
        }
        let git_dir = self.git_dir_path();
        let op = if ids.len() == 1 { format!("Cherry-pick {}", short(&ids[0])) } else { format!("Cherry-pick {} Commits", ids.len()) };
        self.mutate(&op, |dir| {
            let mut picks = oldest_first(dir, &ids)?;
            let before = head(dir)?;
            none_in_progress(&git_dir)?;
            let mut pick = vec!["cherry-pick"];
            if options.take_over {
                let others = foreign(dir, &picks)?;
                for id in &mut picks {
                    let other = others.iter().find(|o| o.id == *id);
                    if other.is_some() || options.note_source { *id = stand_in(dir, id, other, options)? }
                }
            } else if options.note_source {
                pick.push("-x");
            }
            pick.extend(picks.iter().map(String::as_str));
            conflicts_are_fine(dir, git_write(dir, &pick, None))?;
            Ok(undo_start(&git_dir, OperationKind::CherryPick, &before))
        })
    }

    /// Applies only the change commit `id` made to `path` (renamed from `old_path`) to the working
    /// tree and index, three-way like a cherry-pick. A conflict is left as markers in the file.
    pub fn apply_file_change(&self, id: String, path: String, old_path: Option<String>) -> Result<(), CoreError> {
        let git_dir = self.git_dir_path();
        self.mutate(&format!("Apply {path} from {}", short(&id)), |dir| {
            let parent = git(dir, &["rev-parse", "-q", "--verify", &format!("{id}^")], &[1])?;
            let parent = if parent.trim().is_empty() { EMPTY_TREE.to_string() } else { parent.trim().to_string() };
            let mut args = vec!["diff", "--binary", "--no-ext-diff", "--no-textconv", "-M", &parent, &id, "--", &path];
            if let Some(old) = &old_path { args.push(old) }
            let patch = git(dir, &args, &[])?;
            if patch.is_empty() {
                return Err(CoreError::Git { msg: format!("{path} has no changes in {}", short(&id)) });
            }
            let index = index_tree(dir)?;
            let cp = snapshot(dir, &git_dir, "Before applying a file change")?;
            let mut paths = vec![path.as_str()];
            if let Some(old) = &old_path { paths.push(old) }
            let undo = tree_undo(dir, &cp, &index, &paths)?;
            // git exits 1 when the three-way merge leaves conflict markers: the file is still changed.
            // It also does when it refuses, e.g. because the file has unstaged edits.
            conflicts_are_fine(dir, git_write(dir, &["apply", "--3way", "-"], Some(&patch)))?;
            Ok(undo)
        })
    }

    /// Makes `path` in the working tree and index exactly what it is in commit `id`.
    pub fn restore_file(&self, id: String, path: String) -> Result<(), CoreError> {
        let git_dir = self.git_dir_path();
        self.mutate(&format!("Restore {path} from {}", short(&id)), |dir| {
            let index = index_tree(dir)?;
            let cp = snapshot(dir, &git_dir, "Before restoring a file")?;
            let undo = tree_undo(dir, &cp, &index, &[&path])?;
            git_write(dir, &["checkout", &id, "--", &path], None)?;
            Ok(undo)
        })
    }

    /// The name and email new commits get here.
    pub fn identity(&self) -> Result<Identity, CoreError> {
        let dir = self.workdir_path()?;
        let get = |scope: &str, key: &str| git(&dir, &["config", scope, key], &[1]).map(|s| s.trim().to_string());
        let shared = |key: &str| git(&dir, &["config", "--global", "--includes", key], &[1]).map(|s| s.trim().to_string());
        let local = !get("--local", "user.name")?.is_empty() || !get("--local", "user.email")?.is_empty();
        Ok(Identity {
            name: get("--includes", "user.name")?,
            email: get("--includes", "user.email")?,
            local,
            shared_name: shared("user.name")?,
            shared_email: shared("user.email")?,
        })
    }

    /// Sets the name and email for this repository only (`local`), or drops its override and sets
    /// them for every repository. What is in use already is not written, so an identity from an
    /// included file or the system stays where it is.
    pub fn set_identity(&self, name: String, email: String, local: bool) -> Result<(), CoreError> {
        let _guard = self.write_lock.lock().unwrap_or_else(|e| e.into_inner());
        let dir = self.workdir_path()?;
        let scope = if local { "--local" } else { "--global" };
        for (key, value) in [("user.name", name.trim()), ("user.email", email.trim())] {
            if !local {
                git(&dir, &["config", "--local", "--unset-all", key], &[5])?;
                if git(&dir, &["config", "--includes", key], &[1])?.trim() == value {
                    continue;
                }
            }
            if value.is_empty() {
                git(&dir, &["config", scope, "--unset", key], &[5])?;
            } else {
                git_write(&dir, &["config", scope, key, value], None)?;
            }
        }
        Ok(())
    }

    pub fn remotes(&self) -> Result<Vec<RemoteRow>, CoreError> {
        let dir = self.workdir_path()?;
        let names = git(&dir, &["remote"], &[])?;
        names
            .lines()
            .map(|n| Ok(RemoteRow { name: n.into(), url: git(&dir, &["remote", "get-url", n], &[])?.trim().into() }))
            .collect()
    }

    /// Adds remote `name`, or points an existing one at `url`.
    pub fn set_remote(&self, name: String, url: String) -> Result<(), CoreError> {
        self.mutate(&format!("Set Remote {name}"), |dir| {
            let old = git(dir, &["remote", "get-url", &name], &[2])?.trim().to_string();
            if old.is_empty() {
                git_write(dir, &["remote", "add", &name, &url], None)?;
                Ok(vec![argv(&["remote", "remove", &name])])
            } else {
                git_write(dir, &["remote", "set-url", &name, &url], None)?;
                Ok(vec![argv(&["remote", "set-url", &name, &old])])
            }
        })
    }

    /// Removes remote `name` and its remote-tracking branches. Undo adds it back (fetch to get
    /// the branches again).
    pub fn remove_remote(&self, name: String) -> Result<(), CoreError> {
        self.mutate(&format!("Remove Remote {name}"), |dir| {
            let url = git(dir, &["remote", "get-url", &name], &[])?.trim().to_string();
            git_write(dir, &["remote", "remove", &name], None)?;
            Ok(vec![argv(&["remote", "add", &name, &url])])
        })
    }
}
