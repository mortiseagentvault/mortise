//! The policy keystore's program, in three parts that one aggregate proves together.
//!
//! The draft's program checks a user's operation, and last that `signature` is a leanVM proof that `policy` accepted it.
//! That last check is a verifier of its own, too long for the same run, so the program runs in parts:
//!
//! ```text
//!     operation    every check but the last, on the public parameters; and what the proof claims of the policy's program
//!     signature    the policy's proof, short of what it claims of the policy's program and of the VM's circuits
//!     circuits     what it claims of the VM's circuits
//! ```
//!
//! Each part commits to its number, to what it shares with the next as a hiding link, and the first to the public parameters.
//! So the three outputs name the operation, and nothing of the policy, its proof or where it is stored.
#![no_main]

use keystore::{Bytes32, Part, Private, Public, address, check, link_circuits, link_run};
use leanvm::Output;
use leanvm::inside::{Claim, DeferredClaims, Header, Key, Tapes};
use leanvm_guest::{commit, read, read_slice};
use stateproof::{Address, Node};

mod sys;

leanvm_guest::advice_words!(1 << 18);

/// The policy store, fixed by the program and so by its digest.
const STORE: Address = address(env!("POLICY_STORE_ADDRESS"));

/// The VM's circuits, compiled: `tapes.bin`, which the host's tests check against the circuits.
static TAPES: &Aligned<[u8]> = &Aligned(*include_bytes!("../tapes.bin"));

/// Bytes aligned as words.
#[repr(align(8))]
struct Aligned<T: ?Sized>(T);

/// A list of words: their number, then the words.
fn words() -> &'static [u64] {
    read_slice(*read::<u64>() as usize)
}

/// A trie's nodes: their count, then each one's length in bytes and words, read as the walk takes them.
fn nodes() -> impl Iterator<Item = Node<'static>> {
    let n = *read::<u64>();
    (0..n).map(|_| {
        let len = *read::<u64>() as usize;
        Node::new(read_slice(len.div_ceil(8)), len).expect("the words hold the bytes")
    })
}

/// The nodes of a proof, whose count is read when the walk starts: after the proof before it.
fn proof() -> impl Iterator<Item = Node<'static>> {
    core::iter::once_with(nodes).flatten()
}

#[unsafe(no_mangle)]
extern "C" fn main() {
    let part = *read::<u64>();
    commit(&part);
    match Part::of(part).expect("a part of the program") {
        Part::Operation => operation(),
        Part::Signature => signature(),
        Part::Circuits => circuits(),
    }
}

/// The public parameters, the blind, the policy's key, what its proof claims of the program and the key's opening there, then the private parameters.
fn operation() {
    let public = read::<[u64; Public::WORDS]>();
    commit(public);
    let public = Public::from_words(public).expect("canonical public parameters");
    let blind = read::<Bytes32>();
    let policy = Key::from_words(read()).expect("a program's key");
    let (claim, opening) = (words(), words());

    let next = || *read::<Bytes32>();
    let private = Private {
        policy_key: next(),
        secret: next(),
        salt: next(),
        policy_hash: next(),
        policy: policy.digest(),
        account_proof: proof(),
        storage_proof: proof(),
    };
    let run = check(&STORE, &public, private).expect("the keystore's statement holds");
    commit(&link_run(blind, &policy.header().words(), &run.output(), claim));
    let claim = Claim::from_words(claim).expect("a claim on a program");
    policy.settle(&claim, opening).expect("the claim on the policy's program holds");
}

/// Both blinds, the policy's header, its run's output, then the proof.
fn signature() {
    let (to_run, to_circuits) = (read::<Bytes32>(), read::<Bytes32>());
    let (header, output) = (read::<[u64; Header::WORDS]>(), read::<Bytes32>());
    let policy = Header::from_words(header).expect("a program's header");
    let claims = policy.verify_core(Output::new(*output), words()).expect("the policy accepted");
    commit(&link_run(to_run, header, output, &claims.program.words()));
    commit(&link_circuits(to_circuits, &DeferredClaims::circuit_words(&claims.circuits)));
}

/// The blind, then what the proof claims of the VM's circuits.
fn circuits() {
    let blind = read::<Bytes32>();
    let claims = words();
    commit(&link_circuits(blind, claims));
    let claims = DeferredClaims::circuits_from_words(claims).expect("claims on circuits");
    // SAFETY: the file is whole little-endian words, aligned, and passes the tapes' check in the host's tests.
    let tapes = unsafe {
        let bytes = &TAPES.0;
        Tapes::read(core::slice::from_raw_parts(bytes.as_ptr().cast(), bytes.len() / 4))
    };
    DeferredClaims::settle_circuits(&claims, &tapes).expect("the claims on the circuits hold");
}
