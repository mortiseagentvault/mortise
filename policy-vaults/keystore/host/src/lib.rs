//! The owner's side of the keystore: policies, commitments, what each part of the program reads, and the one proof of all parts.

pub mod calls;
pub mod fixture;

use keystore::{Bytes32, Part, PolicyCall, Private, Public, keccak_pair, link_circuits, link_run};
use leansphincs::{PublicKey, SecretKey};
use leanvm::inside::{CommittedProgram, DeferredClaims};
use leanvm::{
    ElfError, HashKind, Heights, Leaf, LeafShape, Output, Program, Proof, ProveError, Prover, Randomness, Rate, Tree,
    TreeError, TreeProof, TreeShape, VerifyError,
};
use leanvm_guest::PublicValues;
use leanvm_guest::keccak::keccak256;
use policy::{Config, MARKER, MAX_KEYS};
use rand_core::{OsRng, TryRngCore};
use serde_json::Value;
use stateproof::Node;
use std::sync::{Arc, OnceLock};
use thiserror::Error;

/// The program's file.
pub const PROGRAM_ELF: &[u8] = include_bytes!("../../elf/program.elf");

/// A policy: any leanVM program that ends with a [call](PolicyCall)'s output, and its commitment.
#[derive(Clone)]
pub struct Policy {
    pub program: Arc<CommittedProgram>,
    pub elf: Vec<u8>,
}

/// Why a file is no policy.
#[derive(Debug, Error)]
pub enum PolicyError {
    #[error("the file is no program: {0}")]
    Elf(#[from] ElfError),
    #[error("the program is past 2^23 instructions, or its image past 2^27 words")]
    TooLong,
    #[error("a policy takes 1 to {MAX_KEYS} keys, each once, and thresholds of 1 to their number")]
    Keys,
}

impl Policy {
    /// The policy a program's file is.
    ///
    /// # Errors
    ///
    /// A file that is no program, or a program past what one commitment holds.
    pub fn from_elf(elf: Vec<u8>) -> Result<Self, PolicyError> {
        let program = CommittedProgram::new(Program::from_elf(&elf)?).ok_or(PolicyError::TooLong)?;
        Ok(Self {
            program: Arc::new(program),
            elf,
        })
    }

    /// A policy of `keys`: so many to spend, so many to replace it.
    ///
    /// # Errors
    ///
    /// A key twice, which would count for two; no key, or too many; a threshold no signers reach, or one none need reach.
    pub fn of_keys(template: &[u8], keys: &[PublicKey], spend: u64, update: u64) -> Result<Self, PolicyError> {
        let words: Vec<[u64; 4]> = keys.iter().map(leansphincs::signers::key_words).collect();
        let twice = words.iter().enumerate().any(|(i, key)| words[..i].contains(key));
        let thresholds = 1..=keys.len() as u64;
        if twice || keys.len() > MAX_KEYS || !thresholds.contains(&spend) || !thresholds.contains(&update) {
            return Err(PolicyError::Keys);
        }
        let mut config = Config {
            marker: MARKER,
            thresholds: [spend, update],
            n_keys: keys.len() as u64,
            keys: [[0; 4]; MAX_KEYS],
        };
        config.keys[..words.len()].copy_from_slice(&words);
        // SAFETY: `Config` is `repr(C)` words with no padding.
        let words: [u64; size_of::<Config>() / 8] = unsafe { core::mem::transmute(config) };
        let bytes: Vec<u8> = words.iter().flat_map(|w| w.to_le_bytes()).collect();
        let marker = &bytes[..16];
        let at: Vec<usize> = (0..template.len() - 16)
            .step_by(8)
            .filter(|&i| &template[i..i + 16] == marker)
            .collect();
        let [at] = at[..] else {
            panic!("the template holds one configuration, not {}", at.len())
        };
        let mut elf = template.to_vec();
        elf[at..at + bytes.len()].copy_from_slice(&bytes);
        Self::from_elf(elf)
    }

    /// The program hash the draft calls `policy`: its key's digest.
    pub fn digest(&self) -> Bytes32 {
        self.program.key().digest()
    }

    /// The program itself.
    pub fn program(&self) -> &Program {
        self.program.program()
    }

    /// The advice of a run accepting `call`, signed by these keys, each with its index.
    pub fn advice(&self, call: &PolicyCall, signers: &[(u64, &SecretKey)]) -> Vec<u64> {
        let message = policy::message(&call.sighash, call.is_update);
        let mut advice = [
            &call.sighash[..],
            &call.root,
            &[call.is_update.into(), signers.len() as u64],
        ]
        .concat();
        for (index, key) in signers {
            advice.push(*index);
            let signature = key.sign(&message).expect("a signature");
            // SAFETY: a signature is words only.
            advice.extend(unsafe { leanvm_guest::as_words_unchecked(&signature) });
        }
        advice
    }
}

/// 32 bytes as words.
pub fn words32(bytes: &[u8; 32]) -> Bytes32 {
    let (words, _) = bytes.as_chunks::<8>();
    std::array::from_fn(|i| u64::from_le_bytes(words[i]))
}

/// Words as the 32 bytes they are.
pub fn bytes32(words: &Bytes32) -> [u8; 32] {
    std::array::from_fn(|i| words[i / 8].to_le_bytes()[i % 8])
}

/// `KECCAK256` of bytes.
pub fn keccak(bytes: &[u8]) -> [u8; 32] {
    bytes32(&keccak256(&to_words(bytes), bytes.len()))
}

pub fn hex32(value: &Bytes32) -> String {
    let bytes = value.iter().flat_map(|w| w.to_le_bytes());
    bytes.fold("0x".into(), |s, b| s + &format!("{b:02x}"))
}

/// The bytes of a hex string.
pub fn unhex(hex: &str) -> Vec<u8> {
    let digits = hex.strip_prefix("0x").expect("0x");
    (0..digits.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&digits[i..i + 2], 16).expect("hex"))
        .collect()
}

/// `KECCAK256(secret, bytes8(index))`: the salt of the account of that index.
pub fn salt(secret: &Bytes32, index: u64) -> Bytes32 {
    keccak256(&[secret[0], secret[1], secret[2], secret[3], index.swap_bytes()], 40)
}

/// `KECCAK256(bytes8(chainid), address)`, the address taking 20 bytes.
pub fn sender_commitment(chain_id: u64, address: &str) -> Bytes32 {
    let mut bytes = chain_id.to_be_bytes().to_vec();
    bytes.extend(unhex(address));
    words32(&keccak(&bytes))
}

/// The hash an update of the key's entry is approved for: `KECCAK256(bytes8(chainid), store, A, nonces[A], new_commitment)`.
///
/// The address takes 20 bytes, and the nonce, a `uint64`, eight.
pub fn update_sighash(chain_id: u64, store: &str, key: &Bytes32, nonce: u64, new_commitment: &Bytes32) -> Bytes32 {
    let mut bytes = chain_id.to_be_bytes().to_vec();
    bytes.extend(unhex(store));
    bytes.extend(bytes32(key));
    bytes.extend(nonce.to_be_bytes());
    bytes.extend(bytes32(new_commitment));
    words32(&keccak(&bytes))
}

fn to_words(bytes: &[u8]) -> Vec<u64> {
    let word = |c: &[u8]| {
        let mut w = [0; 8];
        w[..c.len()].copy_from_slice(c);
        u64::from_le_bytes(w)
    };
    bytes.chunks(8).map(word).collect()
}

/// Bytes as a guest reads them: their number, then their words.
pub fn push_bytes(advice: &mut Vec<u64>, bytes: &[u8]) {
    advice.push(bytes.len() as u64);
    advice.extend(to_words(bytes));
}

/// A trie proof's nodes, as `eth_getProof` gives them.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Nodes(pub Vec<Vec<u8>>);

impl Nodes {
    fn of(list: &Value) -> Self {
        Self(
            list.as_array()
                .expect("nodes")
                .iter()
                .map(|n| unhex(n.as_str().expect("hex")))
                .collect(),
        )
    }

    /// The nodes, and the words they borrow.
    fn words(&self) -> Vec<(Vec<u64>, usize)> {
        self.0.iter().map(|n| (to_words(n), n.len())).collect()
    }
}

/// The branch of one entry of the store: the draft's `branch`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Branch {
    pub account: Nodes,
    pub storage: Nodes,
}

impl Branch {
    /// The branch in an `eth_getProof` answer for one slot.
    pub fn of(answer: &Value) -> Self {
        Self {
            account: Nodes::of(&answer["accountProof"]),
            storage: Nodes::of(&answer["storageProof"][0]["proof"]),
        }
    }
}

/// What the owner keeps, and what the store holds.
#[derive(Clone, Copy, Debug)]
pub struct Witness {
    pub policy_key: Bytes32,
    pub secret: Bytes32,
    pub salt: Bytes32,
    pub policy_hash: Bytes32,
}

/// The draft's checks for this policy, run natively, short of the policy's own proof.
pub fn check(
    store: &str,
    public: &Public,
    w: &Witness,
    policy: &Bytes32,
    branch: &Branch,
) -> Result<PolicyCall, keystore::KeystoreError> {
    let (account, storage) = (branch.account.words(), branch.storage.words());
    let nodes = |list| {
        <[(Vec<u64>, usize)]>::iter(list).map(|(words, len)| Node::new(words, *len).expect("the words hold the bytes"))
    };
    let private = Private {
        policy_key: w.policy_key,
        secret: w.secret,
        salt: w.salt,
        policy_hash: w.policy_hash,
        policy: *policy,
        account_proof: nodes(&account),
        storage_proof: nodes(&storage),
    };
    keystore::check(&keystore::address(store), public, private)
}

/// The commitment a new user computes offline: `KECCAK256(secret, policy)`.
pub fn commitment(secret: &Bytes32, policy: &Bytes32) -> Bytes32 {
    keccak_pair(secret, policy)
}

/// An operation, its witness, and the policy's proof that it accepts: everything the program is shown.
#[derive(Clone)]
pub struct Request {
    pub public: Public,
    pub witness: Witness,
    pub branch: Branch,
    /// The draft's `policy`, whose key and openings the program reads.
    pub policy: Arc<CommittedProgram>,
    /// The draft's `signature`, as words.
    pub proof: Vec<u64>,
    /// What hides what the parts share: 32 random bytes a link, of this request alone.
    blinds: [Bytes32; 2],
}

/// Why a request has no parts.
#[derive(Debug, Error)]
pub enum RequestError {
    #[error("the policy's proof is a zero-knowledge one, and the program reads a plain one, which it hides itself")]
    ZeroKnowledge,
    #[error("the policy's proof: {0}")]
    Policy(#[from] VerifyError),
}

/// What each part of the program reads, and what the parts share, hidden.
#[derive(Clone, Debug)]
pub struct Parts {
    /// Each part's advice, in order.
    pub advice: [Vec<u64>; 3],
    /// The links between the first and the second part, and between the second and the third.
    pub links: [Bytes32; 2],
}

impl Request {
    /// The request of this policy and its proof, under fresh randomness of the operating system.
    ///
    /// # Errors
    ///
    /// A zero-knowledge proof. The program takes a plain one, which its own proof hides.
    pub fn new(
        public: Public,
        witness: Witness,
        branch: Branch,
        policy: &Policy,
        proof: &Proof,
    ) -> Result<Self, RequestError> {
        let proof = proof.to_words().ok_or(RequestError::ZeroKnowledge)?;
        let blind = || std::array::from_fn(|_| OsRng.try_next_u64().expect("the operating system gives randomness"));
        Ok(Self {
            public,
            witness,
            branch,
            policy: Arc::clone(&policy.program),
            proof,
            blinds: [blind(), blind()],
        })
    }

    /// The same request under these blinds, for a test: a blind someone knows, or that two requests share, hides nothing.
    #[cfg(feature = "known-blinds")]
    #[must_use]
    pub fn with_blinds(self, blinds: [Bytes32; 2]) -> Self {
        Self { blinds, ..self }
    }

    /// The output the policy's run must have.
    pub fn run_output(&self) -> Bytes32 {
        let Public {
            sighash,
            root,
            sender_policy_hash,
            ..
        } = self.public;
        PolicyCall {
            policy: [0; 4],
            sighash,
            root,
            is_update: sender_policy_hash.is_none(),
        }
        .output()
    }

    /// The parts' advice, if the policy's proof stands but for what it claims.
    ///
    /// # Errors
    ///
    /// The policy's proof is not of this policy accepting this operation.
    pub fn parts(&self) -> Result<Parts, RequestError> {
        let key = self.policy.key();
        let header = *key.header();
        let output = self.run_output();
        let claims = header
            .verify_core(Output::new(output), &self.proof)
            .map_err(VerifyError::from)?;
        let opening = self.policy.open(&claims.program).map_err(VerifyError::from)?;
        let (program, circuits) = (claims.program.words(), DeferredClaims::circuit_words(&claims.circuits));
        let [to_run, to_circuits] = &self.blinds;
        let list = |advice: &mut Vec<u64>, words: &[u64]| {
            advice.push(words.len() as u64);
            advice.extend(words);
        };

        let mut operation = [
            &[Part::Operation as u64],
            &self.public.words()[..],
            to_run,
            &key.words(),
        ]
        .concat();
        list(&mut operation, &program);
        list(&mut operation, &opening);
        let w = &self.witness;
        for value in [&w.policy_key, &w.secret, &w.salt, &w.policy_hash] {
            operation.extend(value);
        }
        for nodes in [&self.branch.account, &self.branch.storage] {
            operation.push(nodes.0.len() as u64);
            nodes.0.iter().for_each(|n| push_bytes(&mut operation, n));
        }

        let mut signature = [
            &[Part::Signature as u64][..],
            to_run,
            to_circuits,
            &header.words(),
            &output,
        ]
        .concat();
        list(&mut signature, &self.proof);

        let mut of_circuits = [&[Part::Circuits as u64], &to_circuits[..]].concat();
        list(&mut of_circuits, &circuits);
        Ok(Parts {
            advice: [operation, signature, of_circuits],
            links: [
                link_run(to_run, &header.words(), &output, &program),
                link_circuits(to_circuits, &circuits),
            ],
        })
    }
}

/// The shape every part is proven at, whatever the operation, the policy and its proof: so the shape says nothing of them.
///
/// The tables are `ALU`, `LOAD`, `STORE`, `LD`, `SD`, `SHIFT`, `MUL`, `MULH`, `DIV`, `HASH` and `EXT`.
///
/// It holds, and `tests/keystore.rs` and `bin/{deep,long,wide}` measure:
///
/// - a state trie and a store with ten full levels each, over 10^12 keys, and ten more nodes on each path;
/// - a policy of 900,000 instructions, whose key commits to 2^25 words;
/// - a policy's proof at rate 1/16 to 2^25 committed words.
///
/// Past those sizes the cost grows with the logarithm of the size alone, and no run has shown it fits: a key may commit
/// to 2^28 words, and so may a proof. What holds for one policy is what [`Keystore::check`] says of it.
pub fn heights() -> Heights {
    Heights::new([20, 18, 14, 19, 19, 18, 13, 12, 10, 15, 18])
}

/// The rate a policy is to be proven at: the lowest, whose proofs the second part verifies in the fewest instructions.
pub const POLICY_RATE: Rate = Rate::MAX;

/// The rate every part is proven at: the highest, whose proofs are made the fastest.
fn part_rate() -> Rate {
    Rate::MIN
}

/// The prover of the parts, in zero knowledge and at that shape.
pub fn prover(randomness: Randomness) -> Prover {
    Prover::new(part_rate())
        .at_heights(heights())
        .zero_knowledge(randomness)
}

/// The keystore's prover and verifier: the program, and the tree that makes its three parts' proofs one.
///
/// Its shape is this crate's constants, never a proof's: a proof of another shape is refused.
pub struct Keystore {
    tree: Tree<'static>,
}

/// The one proof of an operation, and what its parts share, hidden.
#[derive(Clone, Debug)]
pub struct KeystoreProof {
    pub links: [Bytes32; 2],
    pub root: TreeProof,
}

/// Why an operation has no proof.
#[derive(Debug, Error)]
pub enum KeystoreProofError {
    #[error(transparent)]
    Request(#[from] RequestError),
    #[error("part {part}: {error}")]
    Part { part: usize, error: ProveError },
    #[error(
        "the parts are proven, and not of this operation: the draft's checks do not hold, or the program is another's"
    )]
    Tree(#[from] TreeError),
}

/// The keystore's program: [`PROGRAM_ELF`]'s.
pub fn program() -> &'static Program {
    static PROGRAM: OnceLock<Program> = OnceLock::new();
    PROGRAM.get_or_init(|| Program::from_elf(PROGRAM_ELF).expect("the program's file is one"))
}

impl Default for Keystore {
    fn default() -> Self {
        Self::new()
    }
}

impl Keystore {
    /// The keystore of [`program`].
    pub fn new() -> Self {
        let leaf = LeafShape::at_heights(&heights(), part_rate()).zero_knowledge();
        let shape = TreeShape {
            leaf,
            arity_0: 3,
            arity: 2,
            rate: Rate::MAX,
            claims: None,
        };
        Self {
            tree: Tree::new(program(), shape).expect("the parts' shape has a tree"),
        }
    }

    /// The tree over the parts.
    pub const fn tree(&self) -> &Tree<'static> {
        &self.tree
    }

    /// Whether an operation has a proof: every part accepts, and fits the shape.
    ///
    /// An owner must see this for a spend and for an update by a new policy before the store is set to it.
    /// The store never forgets: a policy whose approval cannot be proven locks what it controls for good.
    ///
    /// # Errors
    ///
    /// What would refuse the proof itself.
    pub fn check(&self, request: &Request) -> Result<(), KeystoreProofError> {
        let heights = heights();
        for (i, advice) in request.parts()?.advice.iter().enumerate() {
            let part = i + 1;
            (program().measure_hidden(advice, &heights)).map_err(|error| KeystoreProofError::Part { part, error })?;
        }
        Ok(())
    }

    /// Prove an operation.
    ///
    /// # Errors
    ///
    /// A policy's proof that is not of this operation, a part that refuses, or one that outgrows the shape.
    pub fn prove(&self, request: &Request, randomness: Randomness) -> Result<KeystoreProof, KeystoreProofError> {
        let Parts { advice, links } = request.parts()?;
        let outputs = outputs(&request.public, &links).map(Output::new);
        let prover = prover(randomness);
        let mut proofs = Vec::new();
        for (i, advice) in advice.iter().enumerate() {
            let run = prover.prove(program(), advice);
            proofs.push(
                run.map_err(|error| KeystoreProofError::Part { part: i + 1, error })?
                    .proof,
            );
        }
        let leaves: Vec<_> = proofs
            .iter()
            .zip(outputs)
            .map(|(proof, output)| Leaf::new(proof, output))
            .collect();
        Ok(KeystoreProof {
            links,
            // Over Keccak: a contract verifies the root.
            root: self.tree.prove_over(&leaves, HashKind::Keccak)?,
        })
    }

    /// Verify that an operation of these public parameters was approved.
    ///
    /// The verifier takes the public parameters from where the draft says, never from the sender.
    /// The links come with the proof: they are the parts' own, and name nothing.
    ///
    /// # Errors
    ///
    /// A proof of another shape, of another operation, or of none, or a root not over Keccak, which a contract refuses.
    pub fn verify(&self, public: &Public, proof: &KeystoreProof) -> Result<(), TreeError> {
        let outputs = outputs(public, &proof.links).map(Output::new);
        self.tree.verify_over(&proof.root, &outputs, HashKind::Keccak)
    }
}

/// The outputs the three parts have: all a verifier needs is the public parameters and the two links.
pub fn outputs(public: &Public, links: &[Bytes32; 2]) -> [Bytes32; 3] {
    let output = |part: Part, public: Option<&Public>, links: &[Bytes32]| {
        let mut values = PublicValues::new();
        values.commit(&(part as u64));
        if let Some(public) = public {
            values.commit(&public.words());
        }
        links.iter().for_each(|link| _ = values.commit(link));
        values.digest()
    };
    [
        output(Part::Operation, Some(public), &links[..1]),
        output(Part::Signature, None, links),
        output(Part::Circuits, None, &links[1..]),
    ]
}
