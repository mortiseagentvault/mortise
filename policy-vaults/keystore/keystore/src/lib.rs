//! The policy keystore's program: the logic of the draft ERC "Private Policy Keystore" (ethereum/ERCs#2413).
//!
//! It shows that a policy approved an operation, or its own replacement, without naming the policy or where it is stored.
//!
//! A `Bytes32` is its bytes in order, eight to a little-endian word, as keccak absorbs them.
//!
//! The draft's last check, that `signature` is a leanVM proof of `policy`, takes a verifier: [`check`] returns the run it
//! must prove. The program splits that verifier into [`Part`]s, tied by hiding links, and one aggregate proves them all.
#![no_std]

use leanvm_guest::Blake2s;
use leanvm_guest::keccak::keccak256;
use stateproof::{Address, Node, ProofError, U256};
use thiserror::Error;

/// 32 bytes.
pub type Bytes32 = [u64; 4];

/// The program's public parameters, in the draft's order.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Public {
    /// `KECCAK256(bytes8(chainid), address_or_note_hash)`: bound by the proof, read by no check.
    pub sender_commitment: Bytes32,
    /// The transaction's or operation's hash.
    pub sighash: Bytes32,
    /// A recent state root.
    pub root: Bytes32,
    /// What the account holds, `KECCAK256(salt, policy_key)`, or NULL for an update.
    pub sender_policy_hash: Option<Bytes32>,
    /// The policy's key in the clear, for the escape hatch and an update.
    pub policy_key_public: Option<Bytes32>,
    /// What the store holds at that key, NULL exactly when the key is.
    pub policy_hash_public: Option<Bytes32>,
}

/// The program's private parameters, `signature` aside.
#[derive(Clone, Copy, Debug)]
pub struct Private<A, S> {
    /// The key the policy is stored under, itself a commitment to the default policy.
    pub policy_key: Bytes32,
    /// The user's secret.
    pub secret: Bytes32,
    /// The account's salt.
    pub salt: Bytes32,
    /// What the store holds at the key, zero if it was never set.
    pub policy_hash: Bytes32,
    /// The policy: a leanVM program's hash, which is the digest of its key.
    pub policy: Bytes32,
    /// `branch`: the state trie's nodes on the store's path.
    pub account_proof: A,
    /// `branch`, continued: the storage trie's nodes on the entry's path.
    pub storage_proof: S,
}

/// A part of the program, which is the first word each part commits to.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u64)]
pub enum Part {
    /// Every check of the draft but the policy's proof, on the public parameters, and its claim on the policy's program.
    Operation = 1,
    /// The policy's proof, short of its claims on programs and circuits.
    Signature = 2,
    /// Its claims on the VM's circuits.
    Circuits = 3,
}

impl Part {
    /// The part of this number.
    pub const fn of(number: u64) -> Option<Self> {
        match number {
            1 => Some(Self::Operation),
            2 => Some(Self::Signature),
            3 => Some(Self::Circuits),
            _ => None,
        }
    }
}

/// The run `signature` must prove: `policy` accepts these public inputs.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PolicyCall {
    /// The leanVM program's hash.
    pub policy: Bytes32,
    pub sighash: Bytes32,
    pub root: Bytes32,
    /// Whether the policy is asked to replace itself rather than to spend.
    pub is_update: bool,
}

/// Why the statement does not hold.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Error)]
pub enum KeystoreError {
    #[error("the account's commitment is not to this key")]
    Sender,
    #[error("one of the public key and the public hash is NULL and the other is not")]
    PublicPair,
    #[error("the branch does not verify: {0}")]
    Branch(#[from] ProofError),
    #[error("the store holds another value at this key")]
    Stored,
    #[error("the policy in force is not this secret's and this policy's")]
    Policy,
}

/// `KECCAK256(a, b)`.
pub fn keccak_pair(a: &Bytes32, b: &Bytes32) -> Bytes32 {
    keccak256(&[a[0], a[1], a[2], a[3], b[0], b[1], b[2], b[3]], 64)
}

/// The slot of `policyCommitments[key]`, the store's first variable.
pub fn slot_of(key: &Bytes32) -> Bytes32 {
    keccak_pair(key, &[0; 4])
}

/// A slot's integer as the 32 bytes it is, most significant first.
fn bytes32(value: &U256) -> Bytes32 {
    [3, 2, 1, 0].map(|i: usize| value[i].swap_bytes())
}

/// Every check of the draft but the policy's own proof, which must show the run returned.
pub fn check<'a>(
    store: &Address,
    public: &Public,
    private: Private<impl IntoIterator<Item = Node<'a>>, impl IntoIterator<Item = Node<'a>>>,
) -> Result<PolicyCall, KeystoreError> {
    let Private { policy_key, secret, salt, policy_hash, policy, account_proof, storage_proof } = private;

    if public.policy_key_public.is_some() != public.policy_hash_public.is_some() {
        return Err(KeystoreError::PublicPair);
    }

    // The account commits to the key, unless this is an update.
    if let Some(committed) = public.sender_policy_hash
        && committed != keccak_pair(&salt, &policy_key)
    {
        return Err(KeystoreError::Sender);
    }

    // The stored value is the public one, or the branch proves it under the root.
    let in_the_clear = public.policy_key_public == Some(policy_key) && public.policy_hash_public == Some(policy_hash);
    if !in_the_clear {
        let account = stateproof::account(&public.root, store, account_proof)?;
        let stored = stateproof::storage(&account.storage_root, &slot_of(&policy_key), storage_proof)?;
        if bytes32(&stored) != policy_hash {
            return Err(KeystoreError::Stored);
        }
    }

    // An entry never set means the default policy, which the key itself commits to.
    let expected = if policy_hash == [0; 4] { policy_key } else { policy_hash };
    if expected != keccak_pair(&secret, &policy) {
        return Err(KeystoreError::Policy);
    }

    Ok(PolicyCall {
        policy,
        sighash: public.sighash,
        root: public.root,
        is_update: public.sender_policy_hash.is_none(),
    })
}

impl Public {
    /// The words a proof commits to.
    pub const WORDS: usize = 27;

    /// The words a proof commits to: a NULL is a zero flag, then zeros.
    pub fn words(&self) -> [u64; Self::WORDS] {
        let mut words = [0; Self::WORDS];
        for (to, from) in words.chunks_exact_mut(4).zip([self.sender_commitment, self.sighash, self.root]) {
            to.copy_from_slice(&from);
        }
        let options = [self.sender_policy_hash, self.policy_key_public, self.policy_hash_public];
        for (to, from) in words[12..].chunks_exact_mut(5).zip(options) {
            if let Some(value) = from {
                to[0] = 1;
                to[1..].copy_from_slice(&value);
            }
        }
        words
    }

    /// The parameters these words are, if any: each has one encoding.
    pub fn from_words(words: &[u64; Self::WORDS]) -> Option<Self> {
        let at = |i: usize| [words[i], words[i + 1], words[i + 2], words[i + 3]];
        let option = |i: usize| match (words[i], at(i + 1)) {
            (0, [0, 0, 0, 0]) => Some(None),
            (1, value) => Some(Some(value)),
            _ => None,
        };
        Some(Self {
            sender_commitment: at(0),
            sighash: at(4),
            root: at(8),
            sender_policy_hash: option(12)?,
            policy_key_public: option(17)?,
            policy_hash_public: option(22)?,
        })
    }
}

impl PolicyCall {
    /// The output of the policy's run: the digest of the public inputs it accepted.
    pub fn output(&self) -> Bytes32 {
        let mut h = Blake2s::new();
        h.update_words(&self.sighash).update_words(&self.root).update_words(&[self.is_update.into()]);
        h.finalize_words()
    }
}

/// What ties the operation to the policy's proof: the policy's header, its run's output, and the proof's claim on the program.
///
/// The blind is 32 random bytes, so the link reveals none of them.
/// The header and the output have one length, and the claim's words hold its own, so the preimage parses one way.
pub fn link_run(blind: &Bytes32, header: &[u64], output: &Bytes32, claim: &[u64]) -> Bytes32 {
    link(*b"ks run 1", blind, &[header, output, claim])
}

/// What ties the policy's proof to its claims on the VM's circuits, under a blind of its own.
pub fn link_circuits(blind: &Bytes32, claims: &[u64]) -> Bytes32 {
    link(*b"ks circ1", blind, &[claims])
}

/// A hiding commitment, separated by its domain from every other.
fn link(domain: [u8; 8], blind: &Bytes32, contents: &[&[u64]]) -> Bytes32 {
    // One block, so that long contents are hashed where they lie.
    let mut h = Blake2s::new();
    h.update_words(&[u64::from_le_bytes(domain), blind[0], blind[1], blind[2], blind[3], 0, 0, 0]);
    for words in contents {
        h.update_words(words);
    }
    h.finalize_words()
}

/// The address of the policy store: 20 bytes, then four zero ones.
pub const fn address(hex: &str) -> Address {
    let hex = hex.as_bytes();
    assert!(hex.len() == 42 && hex[0] == b'0' && hex[1] == b'x', "an address is 0x and 40 digits");
    let mut words = [0; 3];
    let mut i = 0;
    while i < 40 {
        let digit = match hex[2 + i] {
            c @ b'0'..=b'9' => c - b'0',
            c @ b'a'..=b'f' => c - b'a' + 10,
            c @ b'A'..=b'F' => c - b'A' + 10,
            _ => panic!("a hex digit"),
        };
        // The first digit of a byte is its high half.
        words[i / 16] |= (digit as u64) << (8 * (i / 2 % 8) + 4 * (1 - i % 2));
        i += 1;
    }
    words
}
