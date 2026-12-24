//! The fixture's user at a vault: what the vault is made with, and the proofs of what it does.
//!
//! - `vault identity <index>`: the policy's key and its slot, what the vault of this index holds, the second policy's commitment;
//! - `vault spend <index> <vault> <userOp hash> <state.json> <folder>`: a spend, the key's entry read under the state's root;
//! - `vault clear <index> <vault> <userOp hash> <state.json> <folder>`: the same through the escape hatch, the state's entry in the clear;
//! - `vault update <nonce> <state.json> <folder>`: the second policy in place of the one in force.
//!
//! The state is a node's, as [`State::from_node`] reads it.
use keystore::{Public, slot_of};
use keystore_host::fixture::{CHAIN_ID, STORE, State, User};
use keystore_host::{
    Branch, Keystore, Nodes, Request, calls, hex32, sender_commitment, unhex, update_sighash, words32,
};

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    let user = User::new();
    let key = user.policy_key();
    let state = |path: &str| {
        let text = std::fs::read_to_string(path).expect("the state's file");
        State::from_node(&serde_json::from_str(&text).expect("JSON"), &user)
    };
    let nothing = || Branch {
        account: Nodes(vec![]),
        storage: Nodes(vec![]),
    };
    let (request, folder) = match args[..] {
        ["identity", index] => {
            let index = index.parse().expect("an index");
            for value in [
                key,
                slot_of(&key),
                user.sender_policy_hash(index),
                user.second_commitment(),
            ] {
                println!("{}", hex32(&value));
            }
            return;
        }
        [how @ ("spend" | "clear"), index, vault, hash, path, folder] => {
            let (index, state) = (index.parse().expect("an index"), state(path));
            let clear = how == "clear";
            let public = Public {
                sender_commitment: sender_commitment(CHAIN_ID, vault),
                sighash: words32(&unhex(hash).try_into().expect("a hash")),
                root: state.root,
                sender_policy_hash: Some(user.sender_policy_hash(index)),
                policy_key_public: clear.then_some(key),
                policy_hash_public: clear.then_some(state.policy_hash),
            };
            let (policy, signers) = user.in_force(state.policy_hash);
            let proof = User::approve(&public, policy, &signers);
            let branch = if clear { nothing() } else { state.branch };
            let witness = user.witness(index, state.policy_hash);
            (
                Request::new(public, witness, branch, policy, &proof).expect("a plain proof"),
                folder,
            )
        }
        ["update", nonce, path, folder] => {
            let (nonce, state) = (nonce.parse().expect("a nonce"), state(path));
            let public = Public {
                sender_commitment: sender_commitment(CHAIN_ID, STORE),
                sighash: update_sighash(CHAIN_ID, STORE, &key, nonce, &user.second_commitment()),
                root: [0; 4],
                sender_policy_hash: None,
                policy_key_public: Some(key),
                policy_hash_public: Some(state.policy_hash),
            };
            // The second policy takes all its keys to be replaced.
            let (policy, signers) = user.in_force(state.policy_hash);
            let all: Vec<_> = (0..).zip(&user.keys[1..]).map(|(i, (key, _))| (i, key)).collect();
            let proof = User::approve(
                &public,
                policy,
                if state.policy_hash == [0; 4] { &signers } else { &all },
            );
            let witness = user.witness(0, state.policy_hash);
            (
                Request::new(public, witness, nothing(), policy, &proof).expect("a plain proof"),
                folder,
            )
        }
        _ => panic!("vault identity|spend|clear|update ..."),
    };
    calls::write(&Keystore::new(), &request, folder.as_ref()).expect("the files");
}
