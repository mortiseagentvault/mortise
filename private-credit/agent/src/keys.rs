//! What the server's signatures and evidence must be.

use crate::chain::keccak;
use credit_host::{Hash, bytes};
use slh_dsa::{Sha2_128s, Signature, VerifyingKey};

pub const STATE_CONTEXT: &[u8] = b"mortise.credit.state";
pub const CLOSE_CONTEXT: &[u8] = b"mortise.credit.close";

/// Whether the pool would take this signature of a state: its message as `credit::signed` makes it.
pub fn signs_state(pool_key: &[u8; 32], message: &Hash, signature: &[u8]) -> bool {
    signs(pool_key, &bytes(*message), STATE_CONTEXT, signature)
}

/// Whether the pool would close a note on this signature.
pub fn signs_close(pool_key: &[u8; 32], closing: &[u8; 32], signature: &[u8]) -> bool {
    signs(pool_key, closing, CLOSE_CONTEXT, signature)
}

/// What only one who has a state's secret can tell, and which does not tell the secret.
pub fn evidence(secret: &Hash) -> [u8; 32] {
    keccak(&[b"mortise.credit.evidence", &bytes(*secret)[..]].concat())
}

fn signs(pool_key: &[u8; 32], message: &[u8; 32], context: &[u8], signature: &[u8]) -> bool {
    let key = VerifyingKey::<Sha2_128s>::try_from(&pool_key[..]);
    let signature = Signature::<Sha2_128s>::try_from(signature);
    matches!((key, signature), (Ok(key), Ok(signature)) if key.try_verify_with_context(message, context, &signature).is_ok())
}
