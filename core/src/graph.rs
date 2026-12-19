//! Commit graph lane layout. Pure: feed commits newest-first in topo order, get drawing info per row.
//!
//! Each row has a node at `col`. Edges are (from_col, to_col, key of the lane they draw):
//! - `top`: from the row's top edge to its middle,
//! - `bottom`: from the middle to the row's bottom edge.

pub struct Row<K> {
    pub col: u32,
    pub top: Vec<(u32, u32, K)>,
    pub bottom: Vec<(u32, u32, K)>,
}

/// What a lane waits for. A key can carry more than the commit (what the line stands for, see
/// order.rs); `waits_for` says whether it ends at commit `id`.
pub trait Key: Clone + Ord {
    fn waits_for(&self, id: &Self) -> bool {
        self == id
    }

    /// Whether a parent edge with this key goes into a lane that holds `lane`.
    fn joins(&self, lane: &Self) -> bool {
        self == lane
    }
}

impl Key for &str {}

/// Each slot holds the key of the commit that lane is waiting for.
#[derive(Clone)]
pub struct Lanes<K> {
    lanes: Vec<Option<K>>,
}

impl<K: Key> Default for Lanes<K> {
    fn default() -> Self {
        Self { lanes: Vec::new() }
    }
}

impl<K: Key> Lanes<K> {
    /// Lanes that already wait for `waiting`, coming from above the first row.
    pub fn new(waiting: Option<K>) -> Self {
        Self { lanes: vec![waiting] }
    }

    pub fn push(&mut self, id: &K, parents: &[K]) -> Row<K> {
        let before = self.lanes.clone();
        let ends = |l: &Option<K>| l.as_ref().is_some_and(|l| l.waits_for(id));
        let col = before.iter().position(ends).unwrap_or_else(|| self.free_slot());

        let top = before
            .iter()
            .enumerate()
            .filter_map(|(i, l)| l.as_ref().map(|x| (i as u32, if ends(&before[i]) { col } else { i } as u32, x.clone())))
            .collect();

        // Every lane that was waiting for this commit ends here.
        for l in &mut self.lanes {
            if ends(l) {
                *l = None;
            }
        }

        let mut bottom = Vec::new();
        for (n, p) in parents.iter().enumerate() {
            let c = match self.lanes.iter().position(|l| l.as_ref().is_some_and(|l| p.joins(l))) {
                Some(k) => k,
                None => {
                    let c = if n == 0 && self.lanes[col].is_none() { col } else { self.free_slot() };
                    self.lanes[c] = Some(p.clone());
                    c
                }
            };
            bottom.push((col as u32, c as u32, p.clone()));
        }
        for (j, l) in self.lanes.iter().enumerate() {
            if let Some(k) = l
                && before.get(j) == Some(l)
            {
                bottom.push((j as u32, j as u32, k.clone()));
            }
        }
        bottom.sort_unstable();
        bottom.dedup();

        while self.lanes.last() == Some(&None) {
            self.lanes.pop();
        }
        Row { col: col as u32, top, bottom }
    }

    fn free_slot(&mut self) -> usize {
        self.lanes.iter().position(Option::is_none).unwrap_or_else(|| {
            self.lanes.push(None);
            self.lanes.len() - 1
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    type Edges = Vec<(u32, u32)>;

    fn rows(history: &[(&'static str, &[&'static str])]) -> Vec<(u32, Edges, Edges)> {
        let mut lanes = Lanes::default();
        history
            .iter()
            .map(|(id, parents)| {
                let r = lanes.push(id, parents);
                let plain = |v: Vec<(u32, u32, &str)>| v.into_iter().map(|(a, b, _)| (a, b)).collect();
                (r.col, plain(r.top), plain(r.bottom))
            })
            .collect()
    }

    #[test]
    fn linear() {
        assert_eq!(
            rows(&[("c", &["b"]), ("b", &["a"]), ("a", &[])]),
            vec![(0, vec![], vec![(0, 0)]), (0, vec![(0, 0)], vec![(0, 0)]), (0, vec![(0, 0)], vec![])]
        );
    }

    #[test]
    fn branch_and_merge() {
        // m merges a and b, both branched from c.
        assert_eq!(
            rows(&[("m", &["a", "b"]), ("a", &["c"]), ("b", &["c"]), ("c", &[])]),
            vec![
                (0, vec![], vec![(0, 0), (0, 1)]),
                (0, vec![(0, 0), (1, 1)], vec![(0, 0), (1, 1)]),
                (1, vec![(0, 0), (1, 1)], vec![(0, 0), (1, 0)]),
                (0, vec![(0, 0)], vec![]),
            ]
        );
    }

    #[test]
    fn two_tips_share_a_parent() {
        // x and y are separate branch tips on top of c.
        assert_eq!(
            rows(&[("x", &["c"]), ("y", &["c"]), ("c", &[])]),
            vec![
                (0, vec![], vec![(0, 0)]),
                (1, vec![(0, 0)], vec![(0, 0), (1, 0)]),
                (0, vec![(0, 0)], vec![]),
            ]
        );
    }
}
