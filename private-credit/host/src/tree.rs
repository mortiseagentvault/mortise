//! The pool's tree, built from its deposits in order.

use credit::{DEPTH, Hash, node};

/// Every level from the leaves up, each as long as it has nodes above a leaf. The rest are the empty tree's.
#[derive(Clone)]
pub struct Tree {
    levels: Vec<Vec<Hash>>,
    empty: [Hash; DEPTH + 1],
}

impl Default for Tree {
    fn default() -> Self {
        let mut empty = [[0; 4]; DEPTH + 1];
        (0..DEPTH).for_each(|at| empty[at + 1] = node(&empty[at], &empty[at]));
        Self { levels: vec![vec![]; DEPTH + 1], empty }
    }
}

impl Tree {
    pub fn len(&self) -> u64 {
        self.levels[0].len() as u64
    }

    pub fn is_empty(&self) -> bool {
        self.levels[0].is_empty()
    }

    pub fn root(&self) -> Hash {
        self.at(DEPTH, 0)
    }

    fn at(&self, level: usize, index: usize) -> Hash {
        self.levels[level].get(index).copied().unwrap_or(self.empty[level])
    }

    /// Adds the next leaf and returns the root after it.
    pub fn push(&mut self, leaf: Hash) -> Hash {
        let mut index = self.levels[0].len();
        assert!(index < 1 << DEPTH, "the pool takes no more notes");
        self.levels[0].push(leaf);
        for level in 0..DEPTH {
            index /= 2;
            let above = node(&self.at(level, 2 * index), &self.at(level, 2 * index + 1));
            match self.levels[level + 1].get_mut(index) {
                Some(node) => *node = above,
                None => self.levels[level + 1].push(above),
            }
        }
        self.root()
    }

    /// The siblings on the path of one leaf.
    pub fn path(&self, index: u64) -> [Hash; DEPTH] {
        core::array::from_fn(|level| self.at(level, (index as usize >> level) ^ 1))
    }
}
