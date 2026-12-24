//! A proof as the calls the contract takes it in (`onchain/verifier`), none longer than a transaction may be.

use crate::{Keystore, Request, bytes32, keccak, outputs, words32};
use keystore::{Bytes32, Public};
use leanvm::aggregate::{Batch, RootError, RootKey, RootSetup};
use leanvm::{Output, Randomness};
use std::path::Path;

/// The most bytes of data a call may have for its transaction to pass: Arbitrum's sequencer takes 95,000 bytes a
/// transaction unless a chain says otherwise, and the rest of a signed one takes a few hundred.
pub const MAX_CALL: usize = 94_000;

/// `start(bytes)` and `settle(bytes)`.
const START: [u8; 4] = [0x07, 0xa1, 0x01, 0x8e];
const SETTLE: [u8; 4] = [0xd0, 0x32, 0x2f, 0xbf];

/// The hash the contract keeps a statement under.
pub fn statement(public: &Public) -> Bytes32 {
    digest(&public.words())
}

/// `KECCAK256` of the words' bytes.
fn digest(words: &[u64]) -> Bytes32 {
    words32(&keccak(&bytes(words)))
}

fn bytes(words: &[u64]) -> Vec<u8> {
    words.iter().flat_map(|w| w.to_le_bytes()).collect()
}

/// A call of a function of one `bytes` argument, these words.
fn call(selector: [u8; 4], words: &[u64]) -> Vec<u8> {
    let number = |n: usize| {
        let mut word = [0; 32];
        word[24..].copy_from_slice(&(n as u64).to_be_bytes());
        word
    };
    let mut data = [&selector[..], &number(32), &number(8 * words.len())].concat();
    data.extend(bytes(words));
    data.resize(4 + (data.len() - 4).next_multiple_of(32), 0);
    data
}

/// The bytes a call of this many words has.
const fn call_len(words: usize) -> usize {
    4 + 64 + (8 * words).next_multiple_of(32)
}

/// The calls that verify a proof, its statement's first, the others in any order.
///
/// Each takes at most `limit` bytes, or the one batch that is longer.
///
/// # Errors
///
/// A proof that does not verify under the key.
pub fn calls(
    key: &RootKey,
    public: &Public,
    links: &[Bytes32; 2],
    root: &[u64],
    opening: &[u64],
    limit: usize,
) -> Result<Vec<Vec<u8>>, RootError> {
    let parts = key.split(&outputs(public, links).map(Output::new), root, opening)?;
    let mut start = [&public.words()[..], links.as_flattened()].concat();
    for (messages, sums) in parts.messages.iter().zip(&parts.sums) {
        start.push(messages.len() as u64);
        start.extend(*messages);
        start.push(sums.len() as u64);
        start.extend(sums.iter().flat_map(|x| [x.c0, x.c1, x.c2]));
    }
    let batches: Vec<Vec<u64>> = parts.batches.iter().map(|(batch, _)| Batch::to_words(batch)).collect();
    let mut settle = statement(public).to_vec();
    settle.push(batches.len() as u64);
    settle.extend(batches.iter().flat_map(|words| digest(words)));

    // The longest rows first, each in the first call with room for it.
    let mut order: Vec<usize> = (0..batches.len()).collect();
    order.sort_by_key(|&i| std::cmp::Reverse(parts.batches[i].1.len()));
    let mut calls = vec![(START, start)];
    for i in order {
        let rows = parts.batches[i].1;
        // The first call has the batches already, and the others are given them.
        let words = |selector: [u8; 4]| {
            let batch: &[u64] = if selector == START { &[] } else { &batches[i] };
            [&[i as u64], batch, rows].concat()
        };
        let room = calls
            .iter()
            .position(|(selector, data)| call_len(data.len() + words(*selector).len()) <= limit);
        let at = room.unwrap_or_else(|| {
            calls.push((SETTLE, settle.clone()));
            calls.len() - 1
        });
        let (selector, data) = &mut calls[at];
        data.extend(words(*selector));
    }
    Ok(calls
        .into_iter()
        .map(|(selector, data)| call(selector, &data))
        .collect())
}

/// Prove a request and write, in this folder, what a contract verifies it from:
///
/// - `key.bin`: the contract's key, fixed by the keystore's program and its shape;
/// - `public.bin`: the public words and the two links;
/// - `root.bin` and `opening.bin`: the proof's words, and the setup's opening's;
/// - `call<n>.bin`: the calls that verify it, in order, and `statement.bin`, the hash it is then verified under.
///
/// # Errors
///
/// A folder that cannot be written.
///
/// # Panics
///
/// Panics on a request that has no proof.
pub fn write(keystore: &Keystore, request: &Request, folder: &Path) -> std::io::Result<()> {
    let proof = keystore.prove(request, Randomness::Os).expect("a proof");
    keystore.verify(&request.public, &proof).expect("the proof verifies");
    let setup = RootSetup::new(keystore.tree()).expect("a tree of outputs");
    let opening = setup.open(keystore.tree(), &proof.root).expect("an honest root");
    let root = proof.root.to_words();
    let calls = calls(setup.key(), &request.public, &proof.links, &root, &opening, MAX_CALL).expect("it verifies");

    let public = [&request.public.words()[..], proof.links.as_flattened()].concat();
    for (name, words) in [
        ("key", &setup.key().words()[..]),
        ("public", &public),
        ("root", &root),
        ("opening", &opening),
    ] {
        std::fs::write(folder.join(name).with_extension("bin"), bytes(words))?;
    }
    for (i, call) in calls.iter().enumerate() {
        println!("call {i}: {} bytes", call.len());
        std::fs::write(folder.join(format!("call{i}.bin")), call)?;
    }
    std::fs::write(folder.join("statement.bin"), bytes32(&statement(&request.public)))
}
