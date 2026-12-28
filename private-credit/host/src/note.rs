//! A note as its owner holds it. Every secret is drawn from the note's own seed, so the seed and the server's signatures
//! bring all of it back.

use crate::{CLOSE, Hash, Pool, Public, PublicKey, REQUEST, Signature, Tree, Witness, bytes, key_gen};
use leanvm_guest::Blake2s;

/// A state as the pool's `escape` opens it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Opening {
    pub amount: u64,
    pub cost: u64,
    pub blind: Hash,
    pub current: Hash,
    pub next: Hash,
}

#[derive(Clone)]
pub struct Note {
    seed: Hash,
    domain: Hash,
    /// The depositor's address, left-padded.
    pub owner: Hash,
    pub deposit: u64,
    pub expiry: u64,
    pub index: u64,
    /// How many sessions the server signed for.
    pub spends: u64,
    /// The amount before the last session, and what that session cost.
    pub amount: u64,
    pub cost: u64,
    pub signature: Option<Signature>,
}

/// The seed of an owner's `number`th note in a pool. It names the owner, so vaults that share a master share no secret.
pub fn seed(master: &Hash, domain: &Hash, owner: &Hash, number: u64) -> Hash {
    draw("cr.note.", master, &[domain, owner, &[number, 0, 0, 0]])
}

/// The start a deposit names: the hash of its first two nullifiers and a blind.
pub fn start(seed: &Hash, domain: &Hash) -> Hash {
    let [first, second] = [0, 1].map(|k| credit::nullifier(domain, &secret(seed, k)));
    credit::start(&first, &second, &blind(seed, 0))
}

fn draw(label: &str, seed: &Hash, rest: &[&Hash]) -> Hash {
    let mut hash = Blake2s::new();
    hash.update(label.as_bytes()).update(&bytes(*seed));
    rest.iter().for_each(|words| {
        hash.update(&bytes(**words));
    });
    hash.finalize_words()
}

fn secret(seed: &Hash, spend: u64) -> Hash {
    draw("cr.spend", seed, &[&[spend, 0, 0, 0]])
}

fn blind(seed: &Hash, spend: u64) -> Hash {
    draw("cr.blind", seed, &[&[spend, 0, 0, 0]])
}

impl Note {
    /// A note as it is once the pool took its deposit.
    pub fn new(seed: Hash, domain: Hash, owner: Hash, deposit: u64, expiry: u64, index: u64) -> Self {
        Self { seed, domain, owner, deposit, expiry, index, spends: 0, amount: deposit, cost: 0, signature: None }
    }

    /// The one-time secret of a state. Showing it to the server is evidence that the state was spent.
    pub fn secret(&self, spend: u64) -> Hash {
        secret(&self.seed, spend)
    }

    pub fn nullifier(&self, spend: u64) -> Hash {
        credit::nullifier(&self.domain, &self.secret(spend))
    }

    pub fn leaf(&self) -> Hash {
        let start = start(&self.seed, &self.domain);
        credit::leaf(&self.domain, &self.owner, &start, self.deposit, self.expiry, self.index)
    }

    pub fn left(&self) -> u64 {
        self.amount - self.cost
    }

    pub fn opening(&self) -> Opening {
        let [current, next] = [0, 1].map(|k| self.nullifier(self.spends + k));
        Opening { amount: self.amount, cost: self.cost, blind: blind(&self.seed, self.spends), current, next }
    }

    /// The commitment to the state after the next session.
    pub fn next_state(&self) -> Hash {
        let [next, after] = [1, 2].map(|k| self.nullifier(self.spends + k));
        credit::state(&self.leaf(), self.left(), &blind(&self.seed, self.spends + 1), &next, &after)
    }

    /// A request for a session, proven against the tree's present root.
    pub fn request(&self, tree: &Tree, pool: &Pool, now: u64) -> (Public, Witness) {
        self.spend(tree, pool, REQUEST, pool.until(now))
    }

    /// A close, which names the note and what is left of it.
    pub fn close(&self, tree: &Tree, pool: &Pool) -> (Public, Witness) {
        self.spend(tree, pool, CLOSE, 0)
    }

    fn spend(&self, tree: &Tree, pool: &Pool, kind: u64, until: u64) -> (Public, Witness) {
        let (closing, leaf, state) = (kind == CLOSE, self.leaf(), self.opening());
        // Before the server signed anything, the owner signs in its place, under a key no one sees.
        let (key, signature) =
            self.signature.clone().map_or_else(|| self.own_signature(&leaf, &state), |s| (pool.server, s));
        let public = Public {
            kind,
            bound: if closing { 0 } else { pool.cap },
            until,
            closing_amount: if closing { self.left() } else { 0 },
            closing_leaf: if closing { leaf } else { [0; 4] },
            domain: self.domain,
            root: tree.root(),
            server: pool.server,
            nullifier: state.current,
            next_state: if closing { [0; 4] } else { self.next_state() },
            request: [0; 4],
        };
        let witness = Witness {
            owner: self.owner,
            start: start(&self.seed, &self.domain),
            deposit: self.deposit,
            expiry: self.expiry,
            index: self.index,
            siblings: tree.path(self.index),
            first: (self.spends == 0).into(),
            start_blind: blind(&self.seed, 0),
            amount: self.amount,
            cost: self.cost,
            blind: state.blind,
            next_nullifier: state.next,
            key,
            signature,
            next_blind: blind(&self.seed, self.spends + 1),
            after_next: self.nullifier(self.spends + 2),
        };
        (public, witness)
    }

    fn own_signature(&self, leaf: &Hash, state: &Opening) -> (PublicKey, Signature) {
        let (secret, key) = key_gen(bytes(draw("cr.own..", &self.seed, &[])));
        let state = credit::state(leaf, self.amount, &state.blind, &state.current, &state.next);
        (key, secret.sign(&credit::signed(&self.domain, &state, 0)).expect("a signature"))
    }

    /// Holds the state after a session, if the server's signature is of it at that cost.
    pub fn settle(&mut self, pool: &Pool, cost: u64, signature: Signature) -> bool {
        let signed = credit::signed(&self.domain, &self.next_state(), cost);
        if cost > pool.cap || cost > self.left() || leansphincs::verify(&pool.server, &signed, &signature).is_err() {
            return false;
        }
        (self.amount, self.cost, self.signature) = (self.left(), cost, Some(signature));
        self.spends += 1;
        true
    }
}
