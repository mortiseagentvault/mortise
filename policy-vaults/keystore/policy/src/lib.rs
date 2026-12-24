//! A policy of leanSPHINCS keys: one threshold to spend, one to replace the policy.
#![no_std]

use leanvm_guest::Blake2s;
use leansphincs::Message;

/// The most keys one policy holds.
pub const MAX_KEYS: usize = 8;

/// The keys and thresholds, in the program's own image: so its digest commits to them.
#[repr(C)]
pub struct Config {
    /// Where the owner's tool finds the rest in the program's file.
    pub marker: [u64; 2],
    /// The signatures a spend takes, and an update.
    pub thresholds: [u64; 2],
    /// How many of the keys are in use.
    pub n_keys: u64,
    pub keys: [[u64; 4]; MAX_KEYS],
}

/// In the file once: the configuration's alone.
pub const MARKER: [u64; 2] = [u64::from_le_bytes(*b"mortise "), u64::from_le_bytes(*b"policy01")];

/// The domain of what the keys sign.
const APPROVE: [u64; 2] = [u64::from_le_bytes(*b"mortise "), u64::from_le_bytes(*b"approve1")];

/// What each key signs: whether it is an update, and the operation's hash.
pub fn message(sighash: &[u64; 4], is_update: bool) -> Message {
    let mut h = Blake2s::new();
    h.update_words(&APPROVE).update_words(&[is_update.into()]).update_words(sighash);
    h.finalize_words()
}
