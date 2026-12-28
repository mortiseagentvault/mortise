//! Checks one spend and commits what it makes public. A spend that breaks a rule leaves the run without a proof.
#![no_std]
#![no_main]

use credit::{Public, Witness, verify};
use leanvm_guest::{commit, read};

leanvm_guest::advice_words!(1 << 11);

#[unsafe(no_mangle)]
extern "C" fn main() {
    let (public, witness) = (read::<Public>(), read::<Witness>());
    verify(public, witness).expect("the spend follows the rules");
    commit(public);
}
