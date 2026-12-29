//! What the owner of a private credit and its server share: the proof, the pool's tree and a note's states.

mod note;
mod tree;
mod wire;

pub use credit::{CLOSE, DEPTH, Hash, Public, REQUEST, Refused, Witness};
pub use leansphincs::{PublicKey, SecretKey, Signature, key_gen};
pub use note::{Note, Opening, seed, start};
pub use tree::Tree;
pub use wire::{bytes, from_bytes, from_hex, hex, to_bytes, words};

use leanvm::{Heights, Output, Program, Proof, Prover, Randomness, Rate};
use leanvm_guest::{PublicValues, as_words_unchecked};
use std::sync::OnceLock;

/// The program every spend is proven with (`../program`, built by `../build.sh`).
pub const ELF: &[u8] = include_bytes!("../../elf/program.elf");

pub fn program() -> &'static Program {
    static PROGRAM: OnceLock<Program> = OnceLock::new();
    PROGRAM.get_or_init(|| Program::from_elf(ELF).expect("elf/program.elf is a program"))
}

/// What a pool fixes for everyone.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Pool {
    pub domain: Hash,
    /// The server's leanSPHINCS key.
    pub server: PublicKey,
    /// The most a session costs, in millionths of a dollar.
    pub cap: u64,
    /// How long the server has to answer an escape, in seconds.
    pub window: u64,
}

const HOUR: u64 = 3600;

impl Pool {
    /// The time a request made now names: a whole hour, so that it says nothing of who asks, at least a minute past
    /// the window, so that it still holds when the server reads it.
    pub fn until(&self, now: u64) -> u64 {
        (now + self.window + 60).div_ceil(HOUR) * HOUR
    }

    /// The last moment at which a request can be made from a note that expires then.
    pub fn last(&self, expiry: u64) -> u64 {
        (expiry / HOUR * HOUR).saturating_sub(self.window + 60)
    }

    /// Whether the server takes that time.
    pub fn takes(&self, until: u64, now: u64) -> bool {
        let earliest = now + self.window;
        until.is_multiple_of(HOUR) && (earliest..=earliest + 2 * HOUR).contains(&until)
    }
}

/// The shape every spend is proven at, whatever it spends: so the shape says nothing of it.
///
/// `ALU`, `LOAD`, `STORE`, `LD`, `SD`, `SHIFT`, `MUL`, `MULH`, `DIV`, `HASH` and `EXT`.
pub const HEIGHTS: [usize; 11] = [13, 8, 9, 12, 12, 10, 4, 4, 4, 10, 3];
/// The logarithm of the inverse rate every spend is proven at: the smallest proof.
pub const RATE: u8 = 4;

/// The words the program reads.
pub fn advice(public: &Public, witness: &Witness) -> Vec<u64> {
    // SAFETY: both are `repr(C)` words, with no padding.
    unsafe { [as_words_unchecked(public), as_words_unchecked(witness)].concat() }
}

/// The output that proves these public inputs.
pub fn output(public: &Public) -> Hash {
    let mut values = PublicValues::new();
    values.commit(public);
    values.digest()
}

/// A zero-knowledge proof of a spend, for a spend that follows the rules.
pub fn prove(public: &Public, witness: &Witness) -> Result<Vec<u8>, Refused> {
    credit::verify(public, witness)?;
    let rate = Rate::new(RATE).expect("a rate leanVM has");
    let prover = Prover::new(rate).at_heights(Heights::new(HEIGHTS)).zero_knowledge(Randomness::Os);
    Ok(prover.prove(program(), &advice(public, witness)).expect("a spend that follows the rules").proof.to_bytes())
}

/// Whether the proof is of these public inputs.
pub fn proves(public: &Public, proof: &[u8]) -> bool {
    Proof::from_bytes(proof).is_ok_and(|proof| program().verify(Output::new(output(public)), &proof).is_ok())
}
