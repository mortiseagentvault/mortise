//! Proves a spend in zero knowledge, whole, and verifies it: prove [first|second]
use keystore_host::Keystore;
use keystore_host::fixture::{State, User};
use leanvm::Randomness;
use std::time::Instant;

fn main() {
    let user = User::new();
    let first = std::env::args().nth(1).as_deref() == Some("first");
    let state = if first {
        State::live(&user)
    } else {
        State::updated(&user)
    };
    let t = Instant::now();
    let request = user.request(0, &state);
    println!(
        "the policy's own proof: {:?}, {} bytes",
        t.elapsed(),
        8 * request.proof.len()
    );
    let t = Instant::now();
    let keystore = Keystore::new();
    println!(
        "the verifier: {:?}, {:?}",
        t.elapsed(),
        keystore.tree().stats(leanvm::Kind::First)
    );
    let t = Instant::now();
    let proof = keystore.prove(&request, Randomness::Os).expect("a proof");
    let bytes = proof.root.to_bytes();
    std::fs::write("/tmp/root.proof", &bytes).unwrap();
    println!("the one proof: {:?}, {} bytes", t.elapsed(), bytes.len());
    let t = Instant::now();
    keystore.verify(&request.public, &proof).expect("the proof verifies");
    println!("  verified in {:?}", t.elapsed());
}
