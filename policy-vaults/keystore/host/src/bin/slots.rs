//! Prints the user's slot and second commitment, which `capture.py` asks nodes about.
use keystore_host::{
    fixture::{STORE, User},
    hex32,
};

fn main() {
    let user = User::new();
    println!(
        "{} {} {}",
        STORE,
        hex32(&keystore::slot_of(&user.policy_key())),
        hex32(&user.second_commitment())
    );
}
