//! Which branch is in which environment, and since when.
//!
//! The history is walked once. Each environment then notes for every commit it has the commit of its own
//! line (first parents, from its tip down) that brought it in, so a branch is a lookup. What git's history
//! can't prove, a squashed or rebased branch, is found by comparing the changes, and said to be probable.

use std::{
    collections::{HashMap, HashSet},
    hash::{DefaultHasher, Hash, Hasher},
    sync::Arc,
};

use gix::ObjectId;

use crate::{
    CoreError, RepoHandle,
    environments::{AppEnvironment, EnvironmentSource, EnvironmentPick, is_release, shared},
    ops::git_until,
    order::History,
    process::StopSignal,
    repo::{ref_commits, shallow},
    text::Text,
};

/// Not in the environment, in `Reach`.
const NONE: u32 = u32::MAX;

/// The newest commits of all environments that a squashed or rebased branch is looked for in.
const COMPARED: usize = 4000;

/// Diffs asked for at once: enough to be worth a process, few enough to stop soon.
const BATCH: usize = 100;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum Presence {
    /// All of the branch.
    In,
    /// An earlier state of it, or some of its commits.
    Partly,
    /// The same changes in other commits: squashed, rebased or cherry-picked.
    Probably,
    /// It was, and then (some of) it was reverted.
    Reverted,
    Out,
}

/// Why a cell says what it does, where the branch's own commits don't.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum PresenceReason {
    /// A commit there says it was cherry-picked from the branch.
    CherryPicked,
    /// Commits there make the same changes.
    SameChanges,
    /// The branch was merged, and its commits were rewritten since.
    Rewritten,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct EnvironmentCell {
    pub presence: Presence,
    pub reason: Option<PresenceReason>,
    /// The commit that brought the branch in, a merge as a rule, with its time and author. None when the
    /// environment was fast-forwarded to the branch: git keeps no trace of when that was.
    pub commit: Option<String>,
    pub time: Option<i64>,
    pub by: Option<String>,
    /// How many of the branch's commits aren't there.
    pub missing: u32,
    /// The first of the environment's releases with it.
    pub release: Option<String>,
    /// The commit that took it out again, and its time.
    pub reverted_by: Option<String>,
    pub reverted_at: Option<i64>,
    /// For what isn't there: whether the changes were compared too, so that a squashed branch would have been found.
    pub compared: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PlacedBranch {
    /// Without the remote: a branch here and its copy on the remote are one.
    pub name: String,
    /// Where it is: its full name, None once it was deleted.
    pub full_name: Option<String>,
    /// Its newest commit, with the time and author.
    pub id: String,
    pub time: i64,
    pub author: String,
    /// It has no commits of its own: new, or main was fast-forwarded to it.
    pub empty: bool,
    /// One for each environment, in their order.
    pub cells: Vec<EnvironmentCell>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct EnvironmentColumn {
    pub environment: AppEnvironment,
    /// The tag or branch it is at; None when there is none (any more).
    pub at: Option<String>,
    pub id: Option<String>,
    pub time: Option<i64>,
    /// Its releases, newest first.
    pub releases: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BranchPlaces {
    pub columns: Vec<EnvironmentColumn>,
    /// Newest first.
    pub branches: Vec<PlacedBranch>,
    /// Deleted branches beyond those asked for.
    pub more_deleted: u32,
}

/// Kept between calls.
#[derive(Default)]
pub struct Places {
    walk: Option<Walk>,
    notes: Notes,
    /// What each commit, or squashed branch, changes (see `prints`).
    pub(crate) prints: HashMap<String, u64>,
    /// The last answer, and what it was asked for: the refs, the environments, how many deleted ones, compared or not.
    last: Option<(Asked, BranchPlaces)>,
}

type Asked = (u64, Vec<EnvironmentPick>, u32, bool);

/// What commit messages tell. Commits never change, so each is read once.
#[derive(Default)]
struct Notes {
    read: gix::hashtable::HashSet<ObjectId>,
    /// The branches a merge names, one for each parent after the first, and its time.
    merges: gix::hashtable::HashMap<ObjectId, (Vec<String>, i64)>,
    /// Commit → the commits that revert it.
    reverts: gix::hashtable::HashMap<ObjectId, Vec<ObjectId>>,
    /// Commit → its cherry-picks (`cherry-pick -x`).
    picks: gix::hashtable::HashMap<ObjectId, Vec<ObjectId>>,
}

#[derive(Default)]
struct Note {
    time: i64,
    merged: Vec<String>,
    reverts: Vec<ObjectId>,
    picked: Vec<ObjectId>,
}

struct Walk {
    refs: u64,
    history: History,
    number: gix::hashtable::HashMap<ObjectId, u32>,
}

impl Walk {
    fn of(&self, id: ObjectId) -> Option<u32> {
        self.number.get(&id).copied()
    }

    fn id(&self, n: u32) -> ObjectId {
        self.history.numbered()[n as usize]
    }

    fn parents(&self, n: u32) -> &[u32] {
        self.history.parents_of(n)
    }

    /// `tip` and its first parents, newest first.
    fn line(&self, tip: u32) -> impl Iterator<Item = u32> {
        std::iter::successors(Some(tip), |&n| self.parents(n).first().copied())
    }

    /// Gives everything that `from` reaches and nobody has yet to `owner`.
    fn claim(&self, owners: &mut [u32], from: u32, owner: u32) {
        let mut open = vec![from];
        while let Some(n) = open.pop() {
            if owners[n as usize] == NONE {
                owners[n as usize] = owner;
                open.extend(self.parents(n));
            }
        }
    }

    /// For every commit that `tip` has, the commit of its line that brought it.
    fn reach(&self, tip: Option<u32>) -> Vec<u32> {
        let mut owners = vec![NONE; self.history.numbered().len()];
        let line: Vec<u32> = tip.into_iter().flat_map(|t| self.line(t)).collect();
        for &n in line.iter().rev() {
            self.claim(&mut owners, n, n);
        }
        owners
    }
}

/// The branches a merge's subject names, as git, GitHub, GitLab and Bitbucket write it. Empty for other
/// subjects, and for a pull, which merges the branch into itself.
pub(crate) fn merged_branches(subject: &str) -> Vec<String> {
    let one = |name: &str| if name.is_empty() { vec![] } else { vec![name.to_string()] };
    if let Some(rest) = subject.strip_prefix("Merge pull request #") {
        let from = rest.split_once(" from ").map_or("", |(_, from)| from.split_whitespace().next().unwrap_or(""));
        return one(from.split_once('/').map_or("", |(_, branch)| branch));
    }
    if let Some(rest) = subject.strip_prefix("Merged in ") {
        return one(rest.split_whitespace().next().unwrap_or(""));
    }
    let quoted = |rest: &str| rest.split('\'').skip(1).step_by(2).map(String::from).collect::<Vec<_>>();
    if let Some(rest) = subject.strip_prefix("Merge remote-tracking branch ") {
        let name = quoted(rest).into_iter().next().unwrap_or_default();
        return one(name.split_once('/').map_or("", |(_, branch)| branch));
    }
    if let Some(rest) = subject.strip_prefix("Merge branches ") {
        return quoted(rest.split(" into ").next().unwrap_or(rest));
    }
    match subject.strip_prefix("Merge branch '").and_then(|r| r.split_once('\'')) {
        Some((name, rest)) if !rest.trim_start().starts_with("of ") => one(name),
        _ => vec![],
    }
}

/// The full commit ids after each `phrase` in `message`.
pub(crate) fn ids_after(message: &str, phrase: &str) -> Vec<ObjectId> {
    let hex = |s: &str| s.split(|c: char| !c.is_ascii_hexdigit()).next().and_then(|s| ObjectId::from_hex(s.as_bytes()).ok());
    message.split(phrase).skip(1).filter_map(hex).collect()
}

fn note(data: &[u8]) -> Note {
    let text = Text::new(data);
    let mut note = Note::default();
    let message = text.message();
    if data.windows(8).take_while(|w| !w.starts_with(b"\n\n")).filter(|w| *w == b"\nparent ").count() > 1 {
        (note.merged, note.time) = (merged_branches(&text.summary()), text.signature("committer").time);
    }
    if message.contains("This reverts commit ") {
        note.reverts = ids_after(&message, "This reverts commit ");
    }
    if message.contains("(cherry picked from commit ") {
        note.picked = ids_after(&message, "(cherry picked from commit ");
    }
    note
}

/// Branches that others go through: they are where work arrives, not work.
pub(crate) fn is_line(name: &str) -> bool {
    ["main", "master", "trunk", "develop", "development"].contains(&name) || shared(name).is_some() || name.starts_with("release/") || name.starts_with("releases/") || name.starts_with("backup/")
}

/// "origin/feature/x" → "feature/x", for a full name.
pub(crate) fn plain<'a>(full: &'a str, remotes: &[String]) -> Option<&'a str> {
    if let Some(name) = full.strip_prefix("refs/heads/") {
        return Some(name);
    }
    let name = full.strip_prefix("refs/remotes/")?;
    remotes.iter().find_map(|r| name.strip_prefix(r.as_str())?.strip_prefix('/'))
}

/// An environment with what is in it.
struct Place {
    reach: Vec<u32>,
    /// For every commit, the first release with it, by its place in `releases`. Empty for a branch.
    first: Vec<u32>,
    /// Oldest first.
    releases: Vec<(String, u32)>,
    /// Commits whose changes were taken out again → the commit that did.
    undone: HashMap<u32, u32>,
}

impl Place {
    fn has(&self, n: u32) -> bool {
        self.reach[n as usize] != NONE
    }
}

/// A branch on its way to a row.
struct Work {
    name: String,
    full_name: Option<String>,
    tip: u32,
    /// Its own commits, newest first: from its tip down to a line it started from, or another branch.
    own: Vec<u32>,
    /// Those that count when some are missing: not the merges that only brought main in.
    counted: Vec<u32>,
    /// What was merged under its name: the merge and the branch's tip then.
    merged: Vec<(u32, u32)>,
}

impl RepoHandle {
    /// Reads the messages of commits not read before, on all cores.
    fn read_notes(&self, notes: &mut Notes, ids: &[ObjectId]) -> Result<(), CoreError> {
        let new: Vec<ObjectId> = ids.iter().copied().filter(|id| !notes.read.contains(id)).collect();
        if new.is_empty() {
            return Ok(());
        }
        let threads = std::thread::available_parallelism().map_or(1, |n| n.get()).min(new.len().div_ceil(1000));
        let parts = std::thread::scope(|s| {
            let jobs: Vec<_> = new
                .chunks(new.len().div_ceil(threads))
                .map(|ids| {
                    let r = self.repo.to_thread_local();
                    s.spawn(move || {
                        let mut found = Vec::new();
                        for &id in ids {
                            let n = note(&r.find_commit(id).map_err(CoreError::git)?.data);
                            if !n.merged.is_empty() || !n.reverts.is_empty() || !n.picked.is_empty() {
                                found.push((id, n));
                            }
                        }
                        Ok::<_, CoreError>(found)
                    })
                })
                .collect();
            jobs.into_iter().map(|j| j.join().expect("a thread reading commits panicked")).collect::<Result<Vec<_>, _>>()
        })?;
        for (id, n) in parts.into_iter().flatten() {
            for reverted in n.reverts {
                notes.reverts.entry(reverted).or_default().push(id);
            }
            for picked in n.picked {
                notes.picks.entry(picked).or_default().push(id);
            }
            if !n.merged.is_empty() {
                notes.merges.insert(id, (n.merged, n.time));
            }
        }
        notes.read.extend(new);
        Ok(())
    }

    /// What each of `asked` changes, as a number: the files and the lines added and removed, without where
    /// they are and what is around them. `asked` are commits, or two trees ("a b") to compare.
    pub(crate) fn print(&self, prints: &mut HashMap<String, u64>, asked: &[String], stop: &StopSignal) -> Result<(), CoreError> {
        let new: Vec<&String> = asked.iter().filter(|a| !prints.contains_key(*a)).collect();
        let dir = self.workdir_path()?;
        const ARGS: [&str; 9] = ["diff-tree", "--stdin", "-r", "-p", "--root", "--no-renames", "--no-ext-diff", "--no-textconv", "--unified=0"];
        let read = |batch: &[&String]| {
            let input: String = batch.iter().map(|a| format!("{a}\n")).collect();
            git_until(&dir, &ARGS, &input, stop).map(|(out, _)| read_prints(&out))
        };
        let threads = std::thread::available_parallelism().map_or(1, |n| n.get());
        for batches in new.chunks(BATCH * threads) {
            let parts = std::thread::scope(|s| {
                let jobs: Vec<_> = batches.chunks(BATCH).map(|batch| s.spawn(|| read(batch))).collect();
                jobs.into_iter().map(|j| j.join().expect("a thread comparing changes panicked")).collect::<Result<Vec<_>, _>>()
            })?;
            for a in batches {
                prints.insert(a.to_string(), 0); // stays so when it changes nothing: git doesn't mention it then
            }
            prints.extend(parts.into_iter().flatten());
        }
        Ok(())
    }
}

/// `git diff-tree --stdin -p`: a line with what was asked, then its diff.
fn read_prints(out: &str) -> Vec<(String, u64)> {
    let mut all: Vec<(String, DefaultHasher)> = Vec::new();
    for line in out.lines() {
        // A diff's own lines begin with a sign, "diff", "@@" and so on.
        let asked = line.split(' ').all(|w| w.len() >= 40 && w.bytes().all(|b| b.is_ascii_hexdigit()));
        if asked {
            all.push((line.to_string(), DefaultHasher::new()));
        } else if let Some((_, print)) = all.last_mut()
            && (line.starts_with(['+', '-', '\\']) || line.starts_with("Binary") || line.starts_with("diff "))
        {
            line.trim_end().hash(print);
        }
    }
    all.into_iter().map(|(asked, print)| (asked, print.finish())).collect()
}

#[uniffi::export]
impl RepoHandle {
    /// Where every branch is among `views`, with up to `deleted` branches that only their merges tell of.
    /// With `compare`, branches that seem not to be there are looked for by their changes, which takes
    /// longer; it can be stopped. What was read is kept, so that the next call is quick.
    pub fn branch_places(&self, views: Vec<EnvironmentPick>, deleted: u32, compare: Option<Arc<StopSignal>>) -> Result<BranchPlaces, CoreError> {
        let version = self.refs_version()?;
        let r = self.repo.to_thread_local();
        let refs: Vec<(String, ObjectId)> = ref_commits(&r)?.into_iter().map(|(full, _, id)| (full, id)).collect();
        let mut remotes: Vec<String> = r.remote_names().iter().map(|n| n.to_string()).collect();
        remotes.sort_by_key(|r| std::cmp::Reverse(r.len()));

        let mut kept = self.places.lock().unwrap_or_else(|e| e.into_inner());
        let Places { walk, notes, prints, last } = &mut *kept;
        let asked = (version, views.clone(), deleted, compare.is_some());
        if let Some((_, places)) = last.as_ref().filter(|(a, _)| *a == asked) {
            return Ok(places.clone());
        }
        if walk.as_ref().is_none_or(|w| w.refs != version) {
            let mut seen = HashSet::new();
            let tips = refs.iter().map(|(_, id)| *id).filter(|id| seen.insert(*id)).collect();
            let history = History::new(&r, tips, shallow(&r), None)?;
            let number = history.numbered().iter().enumerate().map(|(n, id)| (*id, n as u32)).collect();
            self.read_notes(notes, history.numbered())?;
            *walk = Some(Walk { refs: version, history, number });
        }
        let Some(walk) = walk.as_ref() else { unreachable!("made above") };
        let table = Table::new(&r, walk, notes, &refs, &remotes, &views)?;
        let (mut works, more_deleted) = table.branches(deleted as usize);
        works.sort_by_cached_key(|w| (std::cmp::Reverse(table.time(w.tip)), w.name.clone()));
        let cells = match &compare {
            Some(stop) => self.compared(&table, prints, &works, stop)?,
            None => works.iter().map(|w| table.places.iter().map(|p| table.cell(p, w, &|_| None, false)).collect()).collect(),
        };
        let branches = works
            .into_iter()
            .zip(cells)
            .map(|(w, cells)| PlacedBranch {
                name: w.name,
                full_name: w.full_name,
                id: walk.id(w.tip).to_string(),
                time: table.time(w.tip),
                author: table.author(w.tip),
                empty: w.own.is_empty(),
                cells,
            })
            .collect();
        let places = BranchPlaces { columns: table.columns, branches, more_deleted };
        *last = Some((asked, places.clone()));
        Ok(places)
    }
}

impl RepoHandle {
    /// The cells of `works`, with branches also found by their changes.
    fn compared(&self, t: &Table, prints: &mut HashMap<String, u64>, works: &[Work], stop: &StopSignal) -> Result<Vec<Vec<EnvironmentCell>>, CoreError> {
        let open = |w: &&Work| !w.own.is_empty() && t.places.iter().any(|p| t.cell(p, w, &|_| None, false).presence != Presence::In);
        let open: Vec<&Work> = works.iter().filter(open).collect();
        // Only a commit made after the work itself can be a copy of it.
        let begun = |w: &Work| w.own.iter().map(|&n| t.authored(n)).min().unwrap_or(0);
        let oldest = open.iter().map(|w| begun(w)).min().unwrap_or(i64::MAX);
        let single = |n: u32| t.walk.parents(n).len() < 2;
        let mut candidates: Vec<(i64, u32)> = (0..t.walk.history.numbered().len() as u32)
            .filter(|&n| single(n) && t.places.iter().any(|p| p.has(n)))
            .map(|n| (t.time(n), n))
            .filter(|(time, _)| *time >= oldest)
            .collect();
        candidates.sort_by(|a, b| b.cmp(a));
        let reached = if candidates.len() > COMPARED { candidates[COMPARED].0 } else { i64::MIN };
        candidates.truncate(COMPARED);

        // A branch as one change: from where it left main to its tip.
        let whole = |w: &Work| {
            let base = t.left_main(w.tip).or_else(|| t.walk.parents(*w.own.last()?).first().copied())?;
            let tree = |n: u32| t.r.find_commit(t.walk.id(n)).ok()?.tree_id().ok().map(|id| id.detach());
            Some(format!("{} {}", tree(base)?, tree(w.tip)?))
        };
        let wholes: Vec<Option<String>> = open.iter().map(|w| whole(w)).collect();
        let own = open.iter().flat_map(|w| w.counted.iter().copied()).filter(|&n| single(n));
        let mut asked: Vec<String> = own.chain(candidates.iter().map(|(_, n)| *n)).map(|n| t.walk.id(n).to_string()).collect();
        asked.extend(wholes.iter().flatten().cloned());
        asked.sort();
        asked.dedup();
        self.print(prints, &asked, stop)?;

        let print = |asked: &str| prints.get(asked).copied().filter(|p| *p != 0);
        let mut same: HashMap<u64, Vec<u32>> = HashMap::new();
        for (_, n) in &candidates {
            if let Some(p) = print(&t.walk.id(*n).to_string()) {
                same.entry(p).or_default().push(*n);
            }
        }
        let wholes: HashMap<u32, u64> = open.iter().zip(&wholes).filter_map(|(w, a)| Some((w.tip, print(a.as_deref()?)?))).collect();
        let cells = works.iter().map(|w| {
            let mine: HashSet<u32> = w.own.iter().copied().collect();
            let copies = |p: Option<u64>| p.and_then(|p| same.get(&p)).into_iter().flatten().copied().filter(|n| !mine.contains(n)).collect::<Vec<u32>>();
            // None asks for the branch as one change.
            let find = |n: Option<u32>| Some(copies(match n {
                Some(n) => print(&t.walk.id(n).to_string()),
                None => wholes.get(&w.tip).copied(),
            }));
            t.places.iter().map(|p| t.cell(p, w, &find, begun(w) > reached)).collect()
        });
        Ok(cells.collect())
    }
}

struct Table<'a> {
    r: &'a gix::Repository,
    walk: &'a Walk,
    notes: &'a Notes,
    refs: &'a [(String, ObjectId)],
    remotes: &'a [String],
    columns: Vec<EnvironmentColumn>,
    places: Vec<Place>,
    /// What main has.
    main: Option<Vec<u32>>,
    /// Commits of the lines work starts from and arrives at.
    trunk: Vec<bool>,
    /// Names of branches that are such lines.
    lines: HashSet<String>,
}

impl<'a> Table<'a> {
    fn new(
        r: &'a gix::Repository,
        walk: &'a Walk,
        notes: &'a Notes,
        refs: &'a [(String, ObjectId)],
        remotes: &'a [String],
        views: &[EnvironmentPick],
    ) -> Result<Self, CoreError> {
        let mut t = Self { r, walk, notes, refs, remotes, columns: vec![], places: vec![], main: None, trunk: vec![false; walk.history.numbered().len()], lines: HashSet::new() };
        let commit = |full: &str| refs.iter().find(|(f, _)| f == full).and_then(|(_, id)| walk.of(*id));
        let main_tip = main_branch(r, refs).and_then(|full| {
            t.lines.extend(plain(&full, remotes).map(String::from));
            commit(&full)
        });
        t.main = main_tip.map(|n| walk.reach(Some(n)));
        for view in views {
            let mut releases: Vec<(String, u32)> = Vec::new();
            let at = match &view.environment.source {
                EnvironmentSource::Branch { name } => {
                    t.lines.extend(plain(name, remotes).map(String::from));
                    commit(name).map(|n| (plain_name(name), n))
                }
                EnvironmentSource::Tags { pattern } => {
                    let tags = refs.iter().filter_map(|(full, id)| Some((full.strip_prefix("refs/tags/")?, walk.of(*id)?)));
                    releases = tags.filter(|(tag, _)| is_release(pattern, tag)).map(|(tag, n)| (tag.to_string(), n)).collect();
                    releases.sort_by_cached_key(|(tag, n)| (t.time(*n), version_key(tag)));
                    let chosen = view.release.as_ref().and_then(|c| releases.iter().find(|(tag, _)| tag == c));
                    chosen.or(releases.last()).cloned()
                }
            };
            let tip = at.as_ref().map(|(_, n)| *n);
            let mut first = Vec::new();
            if !releases.is_empty() {
                first = vec![NONE; walk.history.numbered().len()];
                for (i, (_, n)) in releases.iter().enumerate() {
                    walk.claim(&mut first, *n, i as u32);
                    t.follow(*n);
                }
            }
            if let Some(n) = tip {
                t.follow(n);
            }
            t.columns.push(EnvironmentColumn {
                environment: view.environment.clone(),
                id: tip.map(|n| walk.id(n).to_string()),
                time: tip.map(|n| t.time(n)),
                at: at.map(|(name, _)| name),
                releases: releases.iter().rev().map(|(tag, _)| tag.clone()).collect(),
            });
            t.places.push(Place { reach: walk.reach(tip), first, releases, undone: HashMap::new() });
        }
        for (full, id) in refs {
            let Some(name) = plain(full, remotes) else { continue };
            if (is_line(name) || t.lines.contains(name)) && let Some(n) = walk.of(*id) {
                t.follow(n);
            }
        }
        // Release branches are often deleted after their merge; what they had wasn't one feature's.
        for (merge, (names, _)) in &notes.merges {
            let Some(merge) = walk.of(*merge) else { continue };
            for (name, &from) in names.iter().zip(walk.parents(merge).iter().skip(1)) {
                if is_line(name) || t.lines.contains(name) {
                    t.follow(from);
                }
            }
        }
        for i in 0..t.places.len() {
            t.places[i].undone = t.undone(&t.places[i]);
        }
        Ok(t)
    }

    fn follow(&mut self, tip: u32) {
        let mut next = Some(tip);
        while let Some(n) = next.filter(|&n| !self.trunk[n as usize]) {
            self.trunk[n as usize] = true;
            next = self.walk.parents(n).first().copied();
        }
    }

    fn signature(&self, n: u32, who: &str) -> (i64, String) {
        let Ok(commit) = self.r.find_commit(self.walk.id(n)) else { return (0, String::new()) };
        let text = Text::new(&commit.data);
        let who = text.signature(who);
        (who.time, text.decode(who.name).into_owned())
    }

    fn time(&self, n: u32) -> i64 {
        self.signature(n, "committer").0
    }

    fn authored(&self, n: u32) -> i64 {
        self.signature(n, "author").0
    }

    fn author(&self, n: u32) -> String {
        self.signature(n, "author").1
    }

    /// A branch's own commits, newest first. `ends` are other branches' tips: what is below one is that branch's.
    fn own(&self, tip: u32, ends: &HashMap<u32, String>, name: &str) -> Vec<u32> {
        let ends = |n: u32| n != tip && ends.get(&n).is_some_and(|other| other != name);
        self.walk.line(tip).take_while(|&n| !self.trunk[n as usize] && !ends(n)).collect()
    }

    /// The commits whose changes a revert took out of `place`, unless the revert was itself reverted.
    fn undone(&self, place: &Place) -> HashMap<u32, u32> {
        fn stands(t: &Table, place: &Place, revert: u32, depth: u32) -> bool {
            // By itself, or with the merge that brought it.
            let gone = |n: u32| depth < 20 && t.reverts(n).any(|r| place.has(r) && stands(t, place, r, depth + 1));
            let merge = place.reach[revert as usize];
            !gone(revert) && (merge == revert || !gone(merge))
        }
        let mut undone = HashMap::new();
        for reverted in self.notes.reverts.keys().filter_map(|id| self.walk.of(*id)).filter(|&n| place.has(n)) {
            let Some(by) = self.reverts(reverted).find(|&r| place.has(r) && stands(self, place, r, 0)) else { continue };
            undone.insert(reverted, by);
            for &from in self.walk.parents(reverted).iter().skip(1) {
                undone.extend(self.walk.line(from).take_while(|&n| !self.trunk[n as usize]).map(|n| (n, by)));
            }
        }
        undone
    }

    fn reverts(&self, n: u32) -> impl Iterator<Item = u32> {
        self.notes.reverts.get(&self.walk.id(n)).into_iter().flatten().filter_map(|id| self.walk.of(*id))
    }

    /// Every branch that is somebody's work, and how many deleted ones there are beyond `deleted`.
    fn branches(&self, deleted: usize) -> (Vec<Work>, u32) {
        let mut live: HashMap<&str, (&str, u32)> = HashMap::new();
        for (full, id) in self.refs {
            let (Some(name), Some(n)) = (plain(full, self.remotes), self.walk.of(*id)) else { continue };
            if is_line(name) || self.lines.contains(name) {
                continue;
            }
            // Of a branch and its copy the one that is further, else the remote's: that is what others see.
            // `refs` is sorted: here first, then the remotes.
            match live.get(name) {
                Some((other, _)) if other.starts_with("refs/remotes/") => {}
                Some((_, here)) if *here != n && self.descends(*here, n) => {}
                _ => drop(live.insert(name, (full, n))),
            }
        }
        let mut merged: HashMap<&str, Vec<(u32, u32)>> = HashMap::new();
        for (merge, (names, _)) in &self.notes.merges {
            let Some(merge) = self.walk.of(*merge) else { continue };
            for (name, &from) in names.iter().zip(self.walk.parents(merge).iter().skip(1)) {
                if !is_line(name) && !self.lines.contains(name) {
                    merged.entry(name).or_default().push((merge, from));
                }
            }
        }
        let ends: HashMap<u32, String> = live.iter().map(|(name, (_, n))| (*n, name.to_string())).collect();
        let work = |name: &str, full: Option<&str>, tip: u32, merged: Vec<(u32, u32)>| {
            let own = self.own(tip, &ends, name);
            let from_main = |n: u32| self.trunk[n as usize] || self.main.as_ref().is_some_and(|m| m[n as usize] != NONE);
            let counted = own.iter().copied().filter(|&n| self.walk.parents(n).iter().skip(1).any(|&p| !from_main(p)) || self.walk.parents(n).len() < 2).collect();
            Work { name: name.into(), full_name: full.map(String::from), tip, own, counted, merged }
        };
        let mut works: Vec<Work> = live.iter().map(|(name, (full, n))| work(name, Some(full), *n, merged.get(name).cloned().unwrap_or_default())).collect();
        let mut gone: Vec<(i64, &str, u32)> = merged
            .iter()
            .filter(|(name, _)| !live.contains_key(*name))
            .filter_map(|(name, merges)| {
                let there = merges.iter().filter(|(m, _)| self.places.iter().any(|p| p.has(*m)));
                let (time, _, tip) = there.map(|(m, from)| (self.notes.merges.get(&self.walk.id(*m)).map_or(0, |(_, time)| *time), *m, *from)).max()?;
                Some((time, *name, tip))
            })
            .collect();
        gone.sort_by(|a, b| b.cmp(a));
        let more = gone.len().saturating_sub(deleted) as u32;
        works.extend(gone.into_iter().take(deleted).map(|(_, name, tip)| work(name, None, tip, merged[name].clone())));
        (works, more)
    }

    /// The newest commit of main that `tip` has, when main doesn't have `tip`.
    fn left_main(&self, tip: u32) -> Option<u32> {
        let main = self.main.as_ref().filter(|m| m[tip as usize] == NONE)?;
        let (mut open, mut seen, mut found) = (vec![tip], HashSet::new(), Vec::new());
        while let Some(n) = open.pop() {
            if main[n as usize] != NONE {
                found.push(n);
            } else if seen.insert(n) {
                open.extend(self.walk.parents(n));
            }
        }
        found.into_iter().max_by_key(|&n| self.time(n))
    }

    /// Whether `n` has `older`, looking no further than main.
    fn descends(&self, n: u32, older: u32) -> bool {
        let (mut open, mut seen) = (vec![n], HashSet::new());
        while let Some(n) = open.pop() {
            if n == older {
                return true;
            }
            if seen.insert(n) && self.main.as_ref().is_none_or(|m| m[n as usize] == NONE) {
                open.extend(self.walk.parents(n));
            }
        }
        self.main.as_ref().is_some_and(|m| m[older as usize] != NONE)
    }

    /// Where `w` stands in `place`. `copies` finds commits that make the same changes as one of the branch's,
    /// or as all of it together (None); it answers None when nothing was compared.
    fn cell(&self, place: &Place, w: &Work, copies: &dyn Fn(Option<u32>) -> Option<Vec<u32>>, far_enough: bool) -> EnvironmentCell {
        let mut cell = EnvironmentCell {
            presence: Presence::Out,
            reason: None,
            commit: None,
            time: None,
            by: None,
            missing: w.counted.len() as u32,
            release: None,
            reverted_by: None,
            reverted_at: None,
            compared: far_enough,
        };
        let newest = if place.has(w.tip) { Some(w.tip) } else { w.own.iter().copied().find(|&n| place.has(n)) };
        if let Some(n) = newest {
            let missing = w.counted.iter().take_while(|&&c| c != n && !place.has(c)).count() as u32;
            self.arrived(&mut cell, place, n);
            (cell.presence, cell.missing) = (if missing == 0 { Presence::In } else { Presence::Partly }, missing);
            let Some((_, by)) = w.own.iter().filter(|&&n| place.has(n)).find_map(|n| place.undone.get_key_value(n)) else {
                if missing > 0 {
                    self.copied(&mut cell, place, w, copies);
                }
                return cell;
            };
            // Reverted, and perhaps brought back in other commits since.
            let after = self.time(*by);
            let again = |n: Option<u32>| copies(n).map(|c| c.into_iter().filter(|&c| self.time(c) >= after && c != *by).collect());
            let mut back = EnvironmentCell { missing: w.counted.len() as u32, ..cell.clone() };
            if self.copied(&mut back, place, w, &again) && back.missing == 0 {
                return back;
            }
            cell.presence = Presence::Reverted;
            (cell.reverted_by, cell.reverted_at) = (Some(self.walk.id(*by).to_string()), Some(after));
            return cell;
        }
        if !w.own.is_empty() && !self.copied(&mut cell, place, w, copies) {
            self.rewritten(&mut cell, place, w);
        }
        cell
    }

    /// Notes when and how commit `n` came into `place`.
    fn arrived(&self, cell: &mut EnvironmentCell, place: &Place, n: u32) {
        let through = place.reach[n as usize];
        (cell.commit, cell.time, cell.by) = (None, None, None);
        // On the line itself: a commit made there, or the branch was fast-forwarded. A copy was made there.
        if through != n || cell.reason.is_some() {
            let (time, by) = self.signature(through, "committer");
            // A merge made on a site has the site as its committer.
            let by = if by == "GitHub" || by == "GitLab" { self.author(through) } else { by };
            (cell.commit, cell.time, cell.by) = (Some(self.walk.id(through).to_string()), Some(time), Some(by));
        }
        cell.release = place.first.get(n as usize).filter(|&&i| i != NONE).map(|&i| place.releases[i as usize].0.clone());
    }

    /// Looks for the branch's missing commits under other ids. True if there are any; `cell` then says so.
    fn copied(&self, cell: &mut EnvironmentCell, place: &Place, w: &Work, copies: &dyn Fn(Option<u32>) -> Option<Vec<u32>>) -> bool {
        // Not one that was itself taken out again.
        let there = |found: Vec<u32>| found.into_iter().filter(|&c| place.has(c) && !place.undone.contains_key(&c)).min_by_key(|&c| self.time(c));
        if let Some(c) = copies(None).and_then(there) {
            (cell.presence, cell.reason, cell.missing) = (Presence::Probably, Some(PresenceReason::SameChanges), 0);
            self.arrived(cell, place, c);
            return true;
        }
        let whole = w.counted.len().min(cell.missing as usize);
        let (mut newest, mut missing) = (None, 0);
        for &n in &w.counted[..whole] {
            let picks = self.notes.picks.get(&self.walk.id(n)).into_iter().flatten().filter_map(|id| self.walk.of(*id)).collect();
            let found = there(picks).map(|c| (c, PresenceReason::CherryPicked)).or_else(|| Some((there(copies(Some(n))?)?, PresenceReason::SameChanges)));
            match found {
                Some(found) => newest = newest.or(Some(found)),
                None => missing += 1,
            }
        }
        let Some((c, reason)) = newest else { return false };
        (cell.presence, cell.reason, cell.missing) = (if missing == 0 { Presence::Probably } else { Presence::Partly }, Some(reason), missing);
        self.arrived(cell, place, c);
        true
    }

    /// The branch was merged here before it was rebased or amended: git keeps the author's time then.
    fn rewritten(&self, cell: &mut EnvironmentCell, place: &Place, w: &Work) {
        let mine: HashSet<(i64, String)> = w.own.iter().map(|&n| self.signature(n, "author")).collect();
        let same = |from: u32| self.walk.line(from).take_while(|&n| !self.trunk[n as usize]).any(|n| mine.contains(&self.signature(n, "author")));
        let earlier = w.merged.iter().filter(|(m, from)| place.has(*m) && !place.undone.contains_key(m) && !place.undone.contains_key(from) && same(*from));
        if let Some((_, from)) = earlier.max_by_key(|(m, _)| self.time(*m)) {
            (cell.presence, cell.reason) = (Presence::Partly, Some(PresenceReason::Rewritten));
            self.arrived(cell, place, *from);
        }
    }
}

fn plain_name(full: &str) -> String {
    full.strip_prefix("refs/heads/").or_else(|| full.strip_prefix("refs/remotes/")).unwrap_or(full).to_string()
}

/// Numbers in order of their value: "v2.10" after "v2.9".
fn version_key(tag: &str) -> Vec<(u64, String)> {
    let mut key = Vec::new();
    let mut rest = tag;
    while !rest.is_empty() {
        let text = rest.find(|c: char| c.is_ascii_digit()).unwrap_or(rest.len());
        let digits = rest[text..].find(|c: char| !c.is_ascii_digit()).map_or(rest.len(), |d| text + d);
        key.push((rest[text..digits].parse().unwrap_or(0), rest[..text].to_string()));
        rest = &rest[digits..];
    }
    key
}

/// The branch work goes out from: what the remote says, else a usual name, else the only one.
fn main_branch(r: &gix::Repository, refs: &[(String, ObjectId)]) -> Option<String> {
    let has = |full: &str| refs.iter().any(|(f, _)| f == full);
    let said = r.find_reference("refs/remotes/origin/HEAD").ok().and_then(|h| h.target().try_name().map(|n| n.as_bstr().to_string()));
    let usual = ["main", "master", "trunk", "develop"].iter().flat_map(|n| [format!("refs/remotes/origin/{n}"), format!("refs/heads/{n}")]);
    said.into_iter().chain(usual).find(|full| has(full)).or_else(|| Some(r.head_name().ok()??.as_bstr().to_string()))
}
