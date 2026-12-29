//! The server's two keys: leanSPHINCS, whose signatures the next proof checks, and SLH-DSA-SHA2-128s, whose signatures
//! the pool checks. Both sign every state.

use anyhow::{Context, Result};
use credit_agent::{
    keys::{CLOSE_CONTEXT, STATE_CONTEXT},
    native::private,
};
use credit_host::{Hash, PublicKey, SecretKey, Signature, bytes, key_gen};
use slh_dsa::{Sha2_128s, SigningKey, VerifyingKey};
use std::{fs, io::Write, os::unix::fs::OpenOptionsExt, path::Path};

/// The seed file: 32 bytes for leanSPHINCS, then the three seeds of FIPS 205.
const SEED: usize = 32 + 3 * 16;

pub struct Keys {
    proof: SecretKey,
    pub proof_key: PublicKey,
    pool: SigningKey<Sha2_128s>,
}

/// A state's two signatures.
#[derive(Clone)]
pub struct Signed {
    pub proof: Signature,
    pub pool: Vec<u8>,
}

impl Keys {
    /// Writes a new seed, which only its owner can read, and never over another.
    pub fn create(path: &Path) -> Result<Self> {
        let mut seed = [0; SEED];
        getrandom::fill(&mut seed).map_err(|error| anyhow::anyhow!("no randomness: {error}"))?;
        let mut file = fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(path)?;
        file.write_all(&seed)?;
        file.sync_all()?;
        Ok(Self::new(&seed))
    }

    pub fn load(path: &Path) -> Result<Self> {
        private(path)?;
        let seed = fs::read(path)?;
        let seed: &[u8; SEED] = seed.as_slice().try_into().context("not a seed file")?;
        Ok(Self::new(seed))
    }

    fn new(seed: &[u8; SEED]) -> Self {
        let (proof, proof_key) = key_gen(seed[..32].try_into().expect("32 bytes"));
        let pool = SigningKey::slh_keygen_internal(&seed[32..48], &seed[48..64], &seed[64..]);
        Self { proof, proof_key, pool }
    }

    /// The pool's SIGNING_KEY.
    pub fn pool_key(&self) -> Vec<u8> {
        let key: &VerifyingKey<Sha2_128s> = self.pool.as_ref();
        key.to_vec()
    }

    pub fn state(&self, domain: &Hash, state: &Hash, cost: u64) -> Signed {
        let message = credit::signed(domain, state, cost);
        let proof = self.proof.sign(&message).expect("a signature");
        Signed { proof, pool: self.sign(&bytes(message), STATE_CONTEXT) }
    }

    /// Consent to close a note, over the pool's closingOf.
    pub fn close(&self, closing: &[u8; 32]) -> Vec<u8> {
        self.sign(closing, CLOSE_CONTEXT)
    }

    fn sign(&self, message: &[u8; 32], context: &[u8]) -> Vec<u8> {
        self.pool.try_sign_with_context(message, context, None).expect("a short context").to_vec()
    }
}
