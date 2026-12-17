//! The order of the history: every commit the tips reach, children above their parents, the same
//! order as `git rev-list --topo-order`. It takes one read of each commit, after which it is a list
//! that stays right for as long as the tips do (commits never change), so `log()` keeps it.

use gix::{
    ObjectId,
    commitgraph::{Graph, Position},
    prelude::FindExt,
};

use crate::{
    CoreError,
    graph::{Lanes, Row},
};

/// The lanes are kept every so many rows, so a page far down doesn't have to lay out all rows above it.
const STEP: usize = 500;

/// About 33 bytes per commit, plus the lanes for each STEP rows that were looked at.
pub struct History {
    pub tips: Vec<ObjectId>,
    /// Where a shallow clone stops: these name parents that aren't there.
    pub shallow: Vec<ObjectId>,
    /// In the order they were found; everything below refers to a commit by its position here.
    ids: Vec<ObjectId>,
    /// Commit n's parents are `parents[first_parent[n]..first_parent[n + 1]]`.
    parents: Vec<u32>,
    first_parent: Vec<u32>,
    order: Vec<u32>,
    lanes: Vec<Lanes<u32>>,
}

impl History {
    pub fn new(r: &gix::Repository, tips: Vec<ObjectId>, shallow: Vec<ObjectId>) -> Result<Self, CoreError> {
        // Git doesn't use the commit-graph in a shallow clone either.
        let graph = if shallow.is_empty() { r.commit_graph_if_enabled().ok().flatten() } else { None };
        let mut h = match graph {
            Some(graph) => Self::find(r, &tips, &[], Some(graph)).or_else(|_| Self::find(r, &tips, &[], None)), // a damaged file
            None => Self::find(r, &tips, &shallow, None),
        }?;
        h.shallow = shallow;
        h.sort(r);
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
        Ok(Self { tips: tips.to_vec(), shallow: Vec::new(), ids, parents, first_parent, order: Vec::new(), lanes: vec![Lanes::default()] })
    }

    /// A commit comes after its last child; a branch is followed down to where it started before the
    /// next one. The newest tip is first.
    fn sort(&mut self, r: &gix::Repository) {
        let mut children = vec![0u32; self.ids.len()];
        for &p in &self.parents {
            children[p as usize] += 1;
        }
        let time = |n: u32| r.find_commit(self.ids[n as usize]).ok().and_then(|c| c.time().ok()).map_or(0, |t| t.seconds);
        let mut ready: Vec<u32> = (0..self.ids.len() as u32).filter(|&n| children[n as usize] == 0).collect();
        ready.sort_by_cached_key(|&n| time(n));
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

    fn parents_of(&self, n: u32) -> &[u32] {
        &self.parents[self.first_parent[n as usize] as usize..self.first_parent[n as usize + 1] as usize]
    }

    /// Every commit, in order.
    pub fn ids(&self) -> Vec<ObjectId> {
        self.order.iter().map(|&n| self.ids[n as usize]).collect()
    }

    /// Rows `skip..skip + limit` with their place in the graph.
    pub fn rows(&mut self, skip: usize, limit: usize) -> Vec<(ObjectId, Row)> {
        let end = skip.saturating_add(limit).min(self.order.len());
        let from = (skip / STEP).min(self.lanes.len() - 1);
        let mut lanes = self.lanes[from].clone();
        let mut rows = Vec::new();
        for n in from * STEP..end {
            if n == self.lanes.len() * STEP {
                self.lanes.push(lanes.clone());
            }
            let commit = self.order[n];
            let row = lanes.push(&commit, self.parents_of(commit));
            if n >= skip {
                rows.push((self.ids[commit as usize], row));
            }
        }
        rows
    }
}
