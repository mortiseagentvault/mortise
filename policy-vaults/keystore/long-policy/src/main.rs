//! A policy that accepts everything, after as much work as it is asked for: how long a policy the program takes.
//!
//! The advice is the public inputs, then the rounds. A round uses every kind of instruction.
#![no_std]
#![no_main]

use core::hint::black_box;
use leanvm_guest::{Blake2s, commit, read};

leanvm_guest::advice_words!(1 << 6);

static mut BYTES: [u8; 512] = [7; 512];

#[unsafe(no_mangle)]
extern "C" fn main() {
    let (sighash, root, is_update) = (read::<[u64; 4]>(), read::<[u64; 4]>(), read::<u64>());
    let rounds = *read::<u64>();
    let mut state = sighash[0] | 1;
    for round in 0..rounds {
        // SAFETY: one thread, and the only reference.
        let bytes = unsafe { &mut *(&raw mut BYTES) };
        let at = (state >> 7) as usize % 512;
        bytes[at] = bytes[at].wrapping_add(round as u8);
        state = state.wrapping_mul(0x5851_F42D_4C95_7F2D).rotate_left(u32::from(bytes[at]) & 63);
        state ^= ((u128::from(state) * u128::from(round | 1)) >> 64) as u64;
        state ^= black_box(state) / (round + 3);
        let mut h = Blake2s::new();
        h.update_words(&[state, round]);
        state ^= h.finalize_words()[0];
    }
    assert!(black_box(state) != 0 || rounds == 0);
    commit(sighash);
    commit(root);
    commit(is_update);
}
