//! One user, two policies, three accounts, and the branches real nodes gave for them.

use crate::{
    Branch, Nodes, POLICY_RATE, Policy, Request, Witness, bytes32, commitment, keccak, salt, sender_commitment, unhex,
    words32,
};
use keystore::{Bytes32, PolicyCall, Public, keccak_pair, slot_of};
use leansphincs::{PublicKey, SecretKey, key_gen};
use leanvm::{Proof, Prover};
use serde_json::Value;

pub const POLICY_ELF: &[u8] = include_bytes!("../../elf/policy.elf");
pub const STORE: &str = include_str!("../../store-address").trim_ascii_end();
pub const CHAIN_ID: u64 = 4663;

/// The user: four keys, a first policy of one of them, and a second of the other three.
pub struct User {
    pub secret: Bytes32,
    pub keys: Vec<(SecretKey, PublicKey)>,
    /// One key, for everything: what the user starts with.
    pub first: Policy,
    /// Two of three keys to spend, all three to replace it.
    pub second: Policy,
}

impl User {
    pub fn new() -> Self {
        let keys: Vec<_> = (0..4u8).map(|i| key_gen([i + 1; 32])).collect();
        let public: Vec<PublicKey> = keys.iter().map(|(_, public)| *public).collect();
        Self {
            secret: keccak_pair(&[1, 2, 3, 4], &[5, 6, 7, 8]),
            first: Policy::of_keys(POLICY_ELF, &public[..1], 1, 1).expect("a policy"),
            second: Policy::of_keys(POLICY_ELF, &public[1..], 2, 3).expect("a policy"),
            keys,
        }
    }

    /// The key `A`, where the user's policy lives.
    pub fn policy_key(&self) -> Bytes32 {
        commitment(&self.secret, &self.first.digest())
    }

    /// The commitment to the second policy, which the store holds once it is set.
    pub fn second_commitment(&self) -> Bytes32 {
        commitment(&self.secret, &self.second.digest())
    }

    /// What the account of this index holds.
    pub fn sender_policy_hash(&self, index: u64) -> Bytes32 {
        keccak_pair(&salt(&self.secret, index), &self.policy_key())
    }

    /// The witness for the account of this index, the store holding `policy_hash`.
    pub fn witness(&self, index: u64, policy_hash: Bytes32) -> Witness {
        Witness {
            policy_key: self.policy_key(),
            secret: self.secret,
            salt: salt(&self.secret, index),
            policy_hash,
        }
    }

    /// The policy in force, the store holding `policy_hash`, with the keys that sign for it.
    pub fn in_force(&self, policy_hash: Bytes32) -> (&Policy, Vec<(u64, &SecretKey)>) {
        let signers =
            |range: std::ops::Range<usize>| (0..).zip(&self.keys[range]).map(|(i, (key, _))| (i, key)).collect();
        if policy_hash == [0; 4] {
            (&self.first, signers(0..1))
        } else {
            (&self.second, signers(1..3))
        }
    }

    /// The proof that this policy accepts the operation, signed by these keys.
    pub fn approve(public: &Public, policy: &Policy, signers: &[(u64, &SecretKey)]) -> Proof {
        let Public {
            sighash,
            root,
            sender_policy_hash,
            ..
        } = *public;
        let call = PolicyCall {
            policy: policy.digest(),
            sighash,
            root,
            is_update: sender_policy_hash.is_none(),
        };
        Prover::new(POLICY_RATE)
            .prove(policy.program(), &policy.advice(&call, signers))
            .expect("the policy accepts")
            .proof
    }

    /// A spend from the account of this index in this state, approved by the policy in force.
    pub fn request(&self, index: u64, state: &State) -> Request {
        let public = self.spend(index, state.root);
        let (policy, signers) = self.in_force(state.policy_hash);
        let proof = Self::approve(&public, policy, &signers);
        Request::new(
            public,
            self.witness(index, state.policy_hash),
            state.branch.clone(),
            policy,
            &proof,
        )
        .expect("a plain proof")
    }

    /// The public parameters of a spend from the account of this index.
    pub fn spend(&self, index: u64, root: Bytes32) -> Public {
        Public {
            sender_commitment: sender_commitment(CHAIN_ID, &format!("0x{:040x}", 0xACC0 + index)),
            sighash: keccak_pair(&[index; 4], &[9; 4]),
            root,
            sender_policy_hash: Some(self.sender_policy_hash(index)),
            policy_key_public: None,
            policy_hash_public: None,
        }
    }
}

impl Default for User {
    fn default() -> Self {
        Self::new()
    }
}

/// A block's state root, and the store's entry at the user's key under it.
pub struct State {
    pub root: Bytes32,
    pub policy_hash: Bytes32,
    pub branch: Branch,
}

impl State {
    fn of(text: &str, user: &User) -> Self {
        Self::from_node(&serde_json::from_str(text).expect("JSON"), user)
    }

    /// What a node says of the user's entry: `slot`, its `value`, the block's `stateRoot`, and `eth_getProof`'s `proof`.
    pub fn from_node(json: &Value, user: &User) -> Self {
        let bytes32 = |hex: &Value| {
            let bytes = unhex(hex.as_str().expect("hex"));
            words32(&bytes.try_into().expect("32 bytes"))
        };
        assert_eq!(
            bytes32(&json["slot"]),
            slot_of(&user.policy_key()),
            "the fixture is another build's: capture it again"
        );
        Self {
            root: bytes32(&json["stateRoot"]),
            policy_hash: bytes32(&json["value"]),
            branch: Branch::of(&json["proof"]),
        }
    }

    /// Robinhood Chain, where the store does not exist yet: the entry is absent, so the first policy is in force.
    pub fn live(user: &User) -> Self {
        Self::of(include_str!("../fixtures/robinhood.json"), user)
    }

    /// A local node, where the store holds the second policy among other entries.
    pub fn updated(user: &User) -> Self {
        Self::of(include_str!("../fixtures/updated.json"), user)
    }

    /// A chain and a store of any size, as the branch shows them: each trie so many nodes deep, the entry holding `policy_hash`.
    ///
    /// The first `full` nodes of each path have all sixteen children, as in a trie of `16^full` keys, and the next `sparse` have two:
    /// those come of keys someone searched for to share the user's prefix, at sixteen times the work a node.
    pub fn deep(user: &User, policy_hash: Bytes32, full: usize, sparse: usize) -> Self {
        let value = rlp(false, &bytes32(&policy_hash));
        let (storage_root, storage) = path(&keccak(&bytes32(&slot_of(&user.policy_key()))), &value, full, sparse);
        // An account: its nonce, its balance, its storage and its code.
        let account = [
            vec![1],
            rlp(false, &[]),
            rlp(false, &storage_root),
            rlp(false, &[7; 32]),
        ]
        .concat();
        let (root, account) = path(&keccak(&unhex(STORE)), &rlp(true, &account), full, sparse);
        Self {
            root: words32(&root),
            policy_hash,
            branch: Branch { account, storage },
        }
    }
}

/// The RLP of a string of bytes, or of a list of encoded items.
fn rlp(list: bool, payload: &[u8]) -> Vec<u8> {
    let short = if list { 0xc0 } else { 0x80 };
    let head = match payload.len() {
        1 if !list && payload[0] < 0x80 => vec![],
        n @ 0..=55 => vec![short + n as u8],
        n => {
            let len: Vec<u8> = n.to_be_bytes().into_iter().skip_while(|&b| b == 0).collect();
            [&[short + 55 + len.len() as u8], &len[..]].concat()
        }
    };
    [head, payload.to_vec()].concat()
}

/// The root and the nodes of a trie's path to `key`: branches of sixteen children, branches of two, then the leaf that holds `value`.
fn path(key: &[u8; 32], value: &[u8], full: usize, sparse: usize) -> ([u8; 32], Nodes) {
    let nibble = |i: usize| {
        (if i.is_multiple_of(2) {
            key[i / 2] >> 4
        } else {
            key[i / 2] & 15
        }) as usize
    };
    let depth = full + sparse;
    // The rest of the key, under a flag that says a leaf and whether it is odd.
    let mut rest = if depth.is_multiple_of(2) {
        vec![0x20]
    } else {
        vec![0x30 | nibble(depth) as u8]
    };
    rest.extend(
        (depth.next_multiple_of(2)..64)
            .step_by(2)
            .map(|i| (nibble(i) << 4 | nibble(i + 1)) as u8),
    );
    let mut nodes = vec![rlp(true, &[rlp(false, &rest), rlp(false, value)].concat())];
    for level in (0..depth).rev() {
        let below = keccak(nodes.last().expect("a node"));
        let children = (0..16).map(|child| match child {
            _ if child == nibble(level) => rlp(false, &below),
            // Another key's node, of which a proof shows the hash alone.
            _ if level < full || child == (nibble(level) + 1) % 16 => rlp(false, &keccak(&[level as u8, child as u8])),
            _ => rlp(false, &[]),
        });
        let node: Vec<u8> = children.chain([rlp(false, &[])]).flatten().collect();
        nodes.push(rlp(true, &node));
    }
    nodes.reverse();
    (keccak(&nodes[0]), Nodes(nodes))
}
