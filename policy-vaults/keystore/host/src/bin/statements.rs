//! The three statements a contract asks about, as the prover hashes them, for the contracts' tests:
//! `statements > ../../contracts/test/fixtures/statements.json`
use keystore::{Bytes32, Public};
use keystore_host::fixture::{CHAIN_ID, STORE, User};
use keystore_host::{calls::statement, hex32, sender_commitment, update_sighash};
use serde_json::json;

fn main() {
    let user = User::new();
    let (key, entry, nonce) = (user.policy_key(), user.second_commitment(), 7);
    let (account, new, root): (_, Bytes32, Bytes32) = (0xACC0, [5; 4], [6; 4]);
    let spend = user.spend(0, root);
    let clear = Public {
        policy_key_public: Some(key),
        policy_hash_public: Some(entry),
        ..user.spend(0, root)
    };
    let update = Public {
        sender_commitment: sender_commitment(CHAIN_ID, STORE),
        sighash: update_sighash(CHAIN_ID, STORE, &key, nonce, &new),
        root: [0; 4],
        sender_policy_hash: None,
        policy_key_public: Some(key),
        policy_hash_public: Some(entry),
    };
    let text = json!({
        "account": format!("0x{account:040x}"),
        "key": hex32(&key),
        "entry": hex32(&entry),
        "nonce": nonce,
        "newCommitment": hex32(&new),
        "root": hex32(&root),
        "sighash": hex32(&spend.sighash),
        "senderPolicyHash": hex32(&user.sender_policy_hash(0)),
        "spend": hex32(&statement(&spend)),
        "spendInTheClear": hex32(&statement(&clear)),
        "update": hex32(&statement(&update)),
    });
    println!("{text:#}");
}
