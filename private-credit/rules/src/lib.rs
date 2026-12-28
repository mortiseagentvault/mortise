//! Private credit: what one spend of a note proves.
//!
//! A deposit is a leaf of the pool's tree. Its owner carries a state off chain: an amount, the nullifier of the next
//! spend and the one after it, hidden in a commitment the server signed with what the last spend cost. A spend shows
//! its nullifier and a commitment to the next state, and proves the rest:
//!
//! ```text
//!   nullifier = H(NULLIFIER | domain | p)
//!   start     = H(START | nullifier_0 | nullifier_1 | blind)
//!   leaf      = H(LEAF | domain | owner | start | deposit, expiry, index)
//!   state     = H(STATE, amount | leaf | blind | nullifier | next_nullifier)
//!   signed    = H(SIGNED, cost | domain | state)
//!   node      = H(left | right)
//! ```
//!
//! The owner is the address that made the deposit, the only one the pool ever pays the note to.
//!
//! The preimage `p` is not in the statement. A request sends it beside the proof, and the server checks it itself: it
//! is the server's evidence, in an escape, that the state was spent. A close sends the nullifier alone, so a server
//! that is asked to close and does not answer has no evidence of a spend it never served. A close also names no next
//! state, so nothing is left to spend once the server has agreed to one.
//!
//! A node has no tag: at 64 bytes it is one compression. Every other hash here has another length, and BLAKE2s hashes
//! the length in.
#![no_std]

use leansphincs::{PublicKey, Signature};
use leanvm_guest::{Words, hash_with};

/// The tree's depth: 2^20 deposits.
pub const DEPTH: usize = 20;

pub type Hash = [u64; 4];

const fn tag(name: [u8; 8]) -> u64 {
    u64::from_le_bytes(name)
}
const NULLIFIER: u64 = tag(*b"cr.null.");
const START: u64 = tag(*b"cr.start");
const LEAF: u64 = tag(*b"cr.leaf.");
const STATE: u64 = tag(*b"cr.state");
const SIGNED: u64 = tag(*b"cr.sign.");

/// A request for service, or for the server's consent to close the note.
pub const REQUEST: u64 = 1;
pub const CLOSE: u64 = 2;

/// What the server sees.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(C)]
pub struct Public {
    /// `REQUEST` or `CLOSE`.
    pub kind: u64,
    /// The most a request may cost: the pool's own cap, the same for all.
    pub bound: u64,
    /// The deposit must live to this time: now, and the escape window past it.
    pub until: u64,
    /// On a close, what the note is worth; else zero.
    pub closing_amount: u64,
    /// On a close, the note; else zero.
    pub closing_leaf: Hash,
    /// The chain and the pool.
    pub domain: Hash,
    /// A root of the pool's tree.
    pub root: Hash,
    /// The server's key, which the pool names.
    pub server: PublicKey,
    /// The nullifier this spends.
    pub nullifier: Hash,
    /// On a request, the next state's commitment; else zero.
    pub next_state: Hash,
    /// The hash of the request itself.
    pub request: Hash,
}
// SAFETY: words, with no padding.
unsafe impl Words for Public {}

/// What only the owner knows.
#[derive(Clone, Debug)]
#[repr(C)]
pub struct Witness {
    pub owner: Hash,
    pub start: Hash,
    pub deposit: u64,
    pub expiry: u64,
    pub index: u64,
    pub siblings: [Hash; DEPTH],
    /// 1 on a note's first spend, else 0.
    pub first: u64,
    pub start_blind: Hash,
    pub amount: u64,
    pub cost: u64,
    pub blind: Hash,
    pub next_nullifier: Hash,
    /// The server's key, or any key of the owner's on a first spend, which no signature came before.
    pub key: PublicKey,
    pub signature: Signature,
    pub next_blind: Hash,
    pub after_next: Hash,
}
// SAFETY: words, with no padding.
unsafe impl Words for Witness {}

/// The rule a spend breaks.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Refused {
    Kind,
    Index,
    Membership,
    Start,
    Key,
    Signature,
    Cost,
    Bound,
    Expired,
    NextState,
    Closing,
}

/// A state's nullifier. It names the pool, so a secret shown in one says nothing in another.
pub fn nullifier(domain: &Hash, preimage: &Hash) -> Hash {
    hash_with(|m| {
        m.write([NULLIFIER]).write(*domain).write(*preimage);
    })
}

pub fn start(first: &Hash, second: &Hash, blind: &Hash) -> Hash {
    hash_with(|m| {
        m.write([START]).write(*first).write(*second).write(*blind);
    })
}

/// A note's leaf. It names its pool and its place, so no two deposits anywhere share one.
pub fn leaf(domain: &Hash, owner: &Hash, start: &Hash, deposit: u64, expiry: u64, index: u64) -> Hash {
    hash_with(|m| {
        m.write([LEAF]).write(*domain).write(*owner).write(*start).write([deposit, expiry, index]);
    })
}

pub fn node(left: &Hash, right: &Hash) -> Hash {
    hash_with(|m| {
        m.write(*left).write(*right);
    })
}

pub fn state(leaf: &Hash, amount: u64, blind: &Hash, nullifier: &Hash, next: &Hash) -> Hash {
    hash_with(|m| {
        m.write([STATE, amount]).write(*leaf).write(*blind).write(*nullifier).write(*next);
    })
}

pub fn signed(domain: &Hash, state: &Hash, cost: u64) -> Hash {
    hash_with(|m| {
        m.write([SIGNED, cost]).write(*domain).write(*state);
    })
}

/// All ones if the words are equal, else zero: a rule that holds on some spends only is masked, never branched on, so
/// the run is as long on a first spend as on any other.
fn differs(a: &Hash, b: &Hash) -> u64 {
    (a[0] ^ b[0]) | (a[1] ^ b[1]) | (a[2] ^ b[2]) | (a[3] ^ b[3])
}

/// Every rule of a spend.
pub fn verify(public: &Public, w: &Witness) -> Result<(), Refused> {
    let ensure = |holds: bool, rule: Refused| if holds { Ok(()) } else { Err(rule) };
    ensure(public.kind == REQUEST || public.kind == CLOSE, Refused::Kind)?;
    ensure(w.first <= 1, Refused::Kind)?;
    let first = 0u64.wrapping_sub(w.first);

    // The note is in the tree.
    ensure(w.index < 1 << DEPTH, Refused::Index)?;
    let leaf = leaf(&public.domain, &w.owner, &w.start, w.deposit, w.expiry, w.index);
    let mut at = leaf;
    for (level, sibling) in w.siblings.iter().enumerate() {
        let right = 0u64.wrapping_sub((w.index >> level) & 1);
        let swap: Hash = core::array::from_fn(|k| (at[k] ^ sibling[k]) & right);
        let left: Hash = core::array::from_fn(|k| at[k] ^ swap[k]);
        let right: Hash = core::array::from_fn(|k| sibling[k] ^ swap[k]);
        at = node(&left, &right);
    }
    ensure(at == public.root, Refused::Membership)?;

    // The state it spends: the deposit's own on a first spend, else one the server signed.
    let current = public.nullifier;
    let opened = start(&current, &w.next_nullifier, &w.start_blind);
    let not_the_deposit = (w.amount ^ w.deposit) | w.cost;
    ensure((differs(&opened, &w.start) | not_the_deposit) & first == 0, Refused::Start)?;
    let not_the_server = (w.key.root[0] ^ public.server.root[0])
        | (w.key.root[1] ^ public.server.root[1])
        | (w.key.public_param[0] ^ public.server.public_param[0])
        | (w.key.public_param[1] ^ public.server.public_param[1]);
    ensure(not_the_server & !first == 0, Refused::Key)?;
    let spent = state(&leaf, w.amount, &w.blind, &current, &w.next_nullifier);
    let message = signed(&public.domain, &spent, w.cost);
    ensure(leansphincs::verify(&w.key, &message, &w.signature).is_ok(), Refused::Signature)?;

    // What is left of it covers the request.
    ensure(w.cost <= w.amount, Refused::Cost)?;
    let left = w.amount - w.cost;
    ensure(left >= public.bound, Refused::Bound)?;
    ensure(w.expiry >= public.until, Refused::Expired)?;

    // The next state holds what is left, under the nullifier this one named. After a close there is none.
    let closing = 0u64.wrapping_sub(u64::from(public.kind == CLOSE));
    let next = state(&leaf, left, &w.next_blind, &w.next_nullifier, &w.after_next);
    ensure(next.map(|word| word & !closing) == public.next_state, Refused::NextState)?;

    // Only a close names the note.
    let named = leaf.map(|word| word & closing);
    ensure(named == public.closing_leaf && left & closing == public.closing_amount, Refused::Closing)
}
