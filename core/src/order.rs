//! The order of the history: every commit the tips reach, children above their parents, the same
//! order as `git rev-list --topo-order` except that HEAD comes first. It takes one read of each
//! commit, after which it is a list that stays right for as long as the tips do (commits never
//! change), so `log()` keeps it.

use std::collections::{HashMap, HashSet};

use gix::{
    ObjectId,
    commitgraph::{Graph, Position},
    prelude::FindExt,
};

use crate::{
    CoreError,
    graph::{Key, Lanes},
    repo::{Edge, EdgeKind},
};

/// The lanes are kept every so many rows, so a page far down doesn't have to lay out all rows above it.
const STEP: usize = 500;

/// No commit, in `fragment`.
const NONE: u32 = u32::MAX;

/// A lane waits for the commit in the low half. The high half says what its line stands for: 0 the
/// commit's own parent edge, `UNCOMMITTED` the working tree above HEAD, else (first hidden commit + 1)
/// a folded branch.
type Slot = u64;
const UNCOMMITTED: u32 = u32::MAX;

fn slot(commit: u32, via: u32) -> Slot {
    (via as u64) << 32 | commit as u64
}

impl Key for Slot {
    fn waits_for(&self, id: &Self) -> bool {
        *self as u32 == *id as u32
    }

    /// Lines to the same commit share a lane, folded or not (one lane per folded branch would make
    /// the graph wider than with the branches open), but not with the working tree's.
    fn joins(&self, lane: &Self) -> bool {
        self.waits_for(lane) && (*lane >> 32) as u32 != UNCOMMITTED
    }
}

/// One row as `rows` lays it out.
pub struct Placed {
    pub id: ObjectId,
    pub col: u32,
    pub top: Vec<Edge>,
    pub bottom: Vec<Edge>,
    /// The merged branch this commit is in, which can be folded (named by its first commit).
    pub fold: Option<ObjectId>,
}

/// About 37 bytes per commit, plus the lanes for each STEP rows that were looked at.
pub struct History {
    pub tips: Vec<ObjectId>,
    /// Where a shallow clone stops: these name parents that aren't there.
    pub shallow: Vec<ObjectId>,
    pub head: Option<ObjectId>,
    /// In the order they were found; everything below refers to a commit by its position here.
    ids: Vec<ObjectId>,
    /// How many of them there are in the repository; the rest are from `extend`.
    found: usize,
    /// Commit n's parents are `parents[first_parent[n]..first_parent[n + 1]]`.
    parents: Vec<u32>,
    first_parent: Vec<u32>,
    order: Vec<u32>,
    lanes: Vec<Lanes<Slot>>,
    /// A merged branch: commits with one parent and one child, from a merge's second (or later) parent
    /// down to where the branch began. `fragment[n]` is the first commit of the one n is in, or NONE.
    /// Made on the first `fold`, which `rows` always follows.
    fragment: Vec<u32>,
    /// What `fold` was last asked for.
    folds: Option<(bool, HashSet<ObjectId>)>,
    /// The rows shown: `order` without the folded branches' commits. Empty when nothing is folded.
    shown: Vec<u32>,
    /// A folded branch's first commit → the commit below its last, where its merge's line now goes.
    folded: HashMap<u32, u32>,
}

impl History {
    pub fn new(r: &gix::Repository, tips: Vec<ObjectId>, shallow: Vec<ObjectId>, head: Option<ObjectId>) -> Result<Self, CoreError> {
        // Git doesn't use the commit-graph in a shallow clone either.
        let graph = if shallow.is_empty() { r.commit_graph_if_enabled().ok().flatten() } else { None };
        let mut h = match graph {
            Some(graph) => Self::find(r, &tips, &[], Some(graph)).or_else(|_| Self::find(r, &tips, &[], None)), // a damaged file
            None => Self::find(r, &tips, &shallow, None),
        }?;
        h.shallow = shallow;
        h.head = head;
        h.sort(r);
        h.lanes = vec![h.start()];
        Ok(h)
    }

    /// Reads all commits once, from git's commit-graph file where it has them.
    fn find(r: &gix::Repository, tips: &[ObjectId], shallow: &[ObjectId], graph: Option<Graph>) -> Result<Self, CoreError> {
        let place = |id: &ObjectId| graph.as_ref().and_then(|g| g.lookup(id));
        let mut known: gix::hashtable::HashMap<ObjectId, u32> = Default::default();
        let mut add = |id: ObjectId, place: Option<Position>, found: &mut Vec<(ObjectId, Option<Position>)>| {
            *known.entry(id).or_insert_with(|| {
                found.push((id, place));
                found.len() as u32 - 1
            })
        };
        let (mut found, mut parents, mut first_parent) = (Vec::new(), Vec::new(), vec![0]);
        for id in tips {
            add(*id, place(id), &mut found);
        }
        let mut buf = Vec::new();
        let mut n = 0;
        while n < found.len() {
            match (found[n], &graph) {
                ((_, Some(at)), Some(g)) => {
                    for p in g.commit_at(at).iter_parents() {
                        let p = p.map_err(CoreError::git)?;
                        parents.push(add(g.id_at(p).into(), Some(p), &mut found));
                    }
                }
                ((id, _), _) if shallow.contains(&id) => {}
                ((id, _), _) => {
                    for p in r.objects.find_commit_iter(&id, &mut buf).map_err(CoreError::git)?.parent_ids() {
                        parents.push(add(p, place(&p), &mut found));
                    }
                }
            }
            first_parent.push(parents.len() as u32);
            n += 1;
        }
        let mut ids: Vec<ObjectId> = found.into_iter().map(|(id, _)| id).collect();
        // These stay as long as the repository is open; growing left them up to twice as large.
        ids.shrink_to_fit();
        parents.shrink_to_fit();
        first_parent.shrink_to_fit();
        Ok(Self {
            tips: tips.to_vec(),
            shallow: Vec::new(),
            head: None,
            found: ids.len(),
            ids,
            parents,
            first_parent,
            order: Vec::new(),
            lanes: Vec::new(),
            fragment: Vec::new(),
            folds: None,
            shown: Vec::new(),
            folded: HashMap::new(),
        })
    }

    /// A commit comes after its last child; a branch is followed down to where it started before the
    /// next one. HEAD is first unless it has children; the other tips follow, newest first.
    fn sort(&mut self, r: &gix::Repository) {
        let mut children = vec![0u32; self.ids.len()];
        for &p in &self.parents {
            children[p as usize] += 1;
        }
        // Commits that aren't made yet are the newest.
        let time = |n: u32| if n as usize >= self.found { i64::MAX } else { r.find_commit(self.ids[n as usize]).ok().and_then(|c| c.time().ok()).map_or(0, |t| t.seconds) };
        let mut ready: Vec<u32> = (0..self.ids.len() as u32).filter(|&n| children[n as usize] == 0).collect();
        let head = self.head_index();
        ready.sort_by_cached_key(|&n| (Some(n) == head, time(n))); // popped from the end
        let mut order = Vec::with_capacity(self.ids.len());
        while let Some(n) = ready.pop() {
            order.push(n);
            for &p in self.parents_of(n) {
                children[p as usize] -= 1;
                if children[p as usize] == 0 {
                    ready.push(p);
                }
            }
        }
        self.order = order;
    }

    pub fn parents_of(&self, n: u32) -> &[u32] {
        &self.parents[self.first_parent[n as usize] as usize..self.first_parent[n as usize + 1] as usize]
    }

    /// Every commit by the number `parents_of` knows it by.
    pub fn numbered(&self) -> &[ObjectId] {
        &self.ids
    }

    /// Every commit, in order.
    pub fn ids(&self) -> Vec<ObjectId> {
        self.order.iter().map(|&n| self.ids[n as usize]).collect()
    }

    /// HEAD's place in `ids`: the tips come first, in their order, and what `extend` adds last.
    fn head_index(&self) -> Option<u32> {
        let h = self.head?;
        let added = || self.ids[self.found..].iter().position(|t| *t == h).map(|n| n + self.found);
        self.tips.iter().position(|t| *t == h).or_else(added).map(|n| n as u32)
    }

    /// Adds commits that aren't made yet, each after its parents, and puts HEAD at `head`: a tip or one of them.
    pub fn extend(&mut self, r: &gix::Repository, made: &[(ObjectId, Vec<ObjectId>)], head: Option<ObjectId>) {
        for (id, parents) in made {
            let at = |p: &ObjectId| self.ids.iter().rposition(|x| x == p).map(|n| n as u32);
            let parents: Vec<u32> = parents.iter().filter_map(at).collect();
            self.parents.extend(parents);
            self.first_parent.push(self.parents.len() as u32);
            self.ids.push(*id);
        }
        self.head = head;
        self.sort(r);
        self.lanes = vec![self.start()];
    }

    /// The lanes above the first row: the working tree's, which waits for HEAD, so HEAD's branch
    /// keeps the first lane down to it.
    fn start(&self) -> Lanes<Slot> {
        Lanes::new(self.head_index().map(|h| slot(h, UNCOMMITTED)))
    }

    fn children(&self) -> Vec<u32> {
        let mut children = vec![0u32; self.ids.len()];
        for &p in &self.parents {
            children[p as usize] += 1;
        }
        children
    }

    /// Folds merged branches: with `all` every one not in `toggled`, else only those in it. A branch is
    /// named by its first commit (`Placed::fold`). The one HEAD is in is never folded.
    pub fn fold(&mut self, all: bool, toggled: &HashSet<ObjectId>) {
        if self.folds.as_ref().is_some_and(|(a, t)| *a == all && t == toggled) {
            return;
        }
        self.folds = Some((all, toggled.clone()));
        if self.fragment.is_empty() {
            let children = self.children();
            let mut fragment = vec![NONE; self.ids.len()];
            for m in 0..self.ids.len() as u32 {
                for &first in self.parents_of(m).iter().skip(1) {
                    let mut n = first;
                    while children[n as usize] == 1 && self.parents_of(n).len() == 1 && fragment[n as usize] == NONE {
                        fragment[n as usize] = first;
                        n = self.parents_of(n)[0];
                    }
                }
            }
            self.fragment = fragment;
        }
        let keep = self.head_index().map_or(NONE, |h| self.fragment.get(h as usize).copied().unwrap_or(NONE));
        let mut folded = HashMap::new();
        for (n, &f) in self.fragment.iter().enumerate() {
            if f == n as u32 && f != keep && all != toggled.contains(&self.ids[n]) {
                let mut end = f;
                while self.fragment[end as usize] == f {
                    end = self.parents_of(end)[0];
                }
                folded.insert(f, end);
            }
        }
        self.shown = if folded.is_empty() {
            Vec::new()
        } else {
            self.order.iter().copied().filter(|&n| !self.hidden(n, &folded)).collect()
        };
        self.folded = folded;
        self.lanes = vec![self.start()];
    }

    fn hidden(&self, n: u32, folded: &HashMap<u32, u32>) -> bool {
        self.fragment.get(n as usize).is_some_and(|f| folded.contains_key(f))
    }

    /// The folded branch that hides `id`, if any.
    pub fn folded_into(&self, id: ObjectId) -> Option<ObjectId> {
        if self.folded.is_empty() {
            return None;
        }
        let n = self.ids.iter().position(|x| *x == id)?;
        self.hidden(n as u32, &self.folded).then(|| self.ids[self.fragment[n] as usize])
    }

    /// The row of `id` among those shown.
    pub fn position(&self, id: ObjectId) -> Option<u32> {
        let shown = if self.folded.is_empty() { &self.order } else { &self.shown };
        shown.iter().position(|&n| self.ids[n as usize] == id).map(|n| n as u32)
    }

    /// Rows `skip..skip + limit` of those shown, with their place in the graph.
    pub fn rows(&mut self, skip: usize, limit: usize) -> Vec<Placed> {
        let shown = if self.folded.is_empty() { &self.order } else { &self.shown };
        let end = skip.saturating_add(limit).min(shown.len());
        let from = (skip / STEP).min(self.lanes.len() - 1);
        let mut lanes = self.lanes[from].clone();
        let mut rows = Vec::new();
        for (n, &commit) in shown.iter().enumerate().take(end).skip(from * STEP) {
            if n == self.lanes.len() * STEP {
                self.lanes.push(lanes.clone());
            }
            // A folded branch's merge goes straight to the commit below the branch.
            let parents: Vec<Slot> = self
                .parents_of(commit)
                .iter()
                .map(|&p| self.folded.get(&p).map_or(slot(p, 0), |&end| slot(end, p + 1)))
                .collect();
            let row = lanes.push(&slot(commit, 0), &parents);
            if n < skip {
                continue;
            }
            let edges = |v: Vec<(u32, u32, Slot)>| {
                v.into_iter()
                    .map(|(from, to, s)| {
                        let kind = match (s >> 32) as u32 {
                            0 => EdgeKind::Parent,
                            UNCOMMITTED => EdgeKind::Uncommitted,
                            f => EdgeKind::Folded { branch: self.ids[f as usize - 1].to_string() },
                        };
                        Edge { from, to, kind }
                    })
                    .collect()
            };
            let f = self.fragment.get(commit as usize).copied().unwrap_or(NONE);
            let foldable = f != NONE && self.head_index().is_none_or(|h| self.fragment[h as usize] != f);
            rows.push(Placed {
                id: self.ids[commit as usize],
                col: row.col,
                top: edges(row.top),
                bottom: edges(row.bottom),
                fold: foldable.then(|| self.ids[f as usize]),
            });
        }
        rows
    }
}
