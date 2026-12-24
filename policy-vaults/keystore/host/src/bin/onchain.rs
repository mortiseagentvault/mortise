//! Proves a spend and writes what a contract verifies it from: onchain [first|second] <folder>
//!
//! See [`keystore_host::calls::write`] for the files.
use keystore_host::fixture::{State, User};
use keystore_host::{Keystore, calls};

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let [which, folder] = &args[..] else {
        panic!("onchain [first|second] <folder>")
    };
    let user = User::new();
    let state = if which == "first" {
        State::live(&user)
    } else {
        State::updated(&user)
    };
    calls::write(&Keystore::new(), &user.request(0, &state), folder.as_ref()).expect("the files");
}
