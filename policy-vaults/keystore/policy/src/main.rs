//! Accepts an operation signed by enough of the policy's keys, each once, in the order of their indices.
//!
//! The advice is the public inputs, the number of signatures, then each one's key index and itself.
#![no_std]
#![no_main]

use leansphincs::{PublicKey, Signature};
use leanvm_guest::{commit, read, read_unchecked};
use policy::{Config, MARKER, MAX_KEYS, message};

leanvm_guest::advice_words!(1 << 13);

#[used]
static CONFIG: Config = Config { marker: MARKER, thresholds: [0; 2], n_keys: 0, keys: [[0; 4]; MAX_KEYS] };

#[unsafe(no_mangle)]
extern "C" fn main() {
    // SAFETY: a static of words. The read is volatile, as the file's words are written after the build.
    let config = unsafe { core::ptr::read_volatile(&raw const CONFIG) };
    let (sighash, root, is_update) = (read::<[u64; 4]>(), read::<[u64; 4]>(), *read::<u64>());
    assert!(is_update <= 1);

    let n = *read::<u64>();
    let threshold = config.thresholds[is_update as usize];
    assert!(threshold > 0 && n >= threshold);
    let message = message(sighash, is_update == 1);
    let mut from = 0;
    for _ in 0..n {
        let index = *read::<u64>();
        assert!(from <= index && index < config.n_keys);
        from = index + 1;
        // SAFETY: both types are words, with no padding, and any words are one.
        let (key, signature) = unsafe {
            (&*(&raw const config.keys[index as usize]).cast::<PublicKey>(), read_unchecked::<Signature>())
        };
        leansphincs::verify(key, &message, signature).expect("every signature verifies");
    }
    commit(sighash);
    commit(root);
    commit(&is_update);
}
