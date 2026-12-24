//! How the program's cost grows with the policy's run, its proof at rate `2^-log`: long <log> <rounds> ...
use keystore::{PolicyCall, Public};
use keystore_host::fixture::User;
use keystore_host::{Branch, Policy, Request, commitment, heights};
use leanvm::{Prover, Rate};

const LONG: &[u8] = include_bytes!("../../../elf/long-policy.elf");

fn main() {
    let program = keystore_host::program();
    let user = User::new();
    let policy = Policy::from_elf(LONG.to_vec()).unwrap();
    // The policy is the user's default one, its key in the clear.
    let key = commitment(&user.secret, &policy.digest());
    let mut witness = user.witness(0, [0; 4]);
    witness.policy_key = key;
    let public = Public {
        sender_policy_hash: Some(keystore::keccak_pair(&witness.salt, &key)),
        policy_key_public: Some(key),
        policy_hash_public: Some([0; 4]),
        ..user.spend(0, [0; 4])
    };
    println!("{:?}", heights());
    let mut args = std::env::args().skip(1).map(|a| a.parse::<u64>().unwrap());
    let rate = Rate::new(args.next().unwrap() as u8).unwrap();
    for rounds in args {
        let call = PolicyCall {
            policy: policy.digest(),
            sighash: public.sighash,
            root: public.root,
            is_update: false,
        };
        let advice = [&call.sighash[..], &call.root, &[0, rounds]].concat();
        let run = Prover::new(rate).prove(policy.program(), &advice).unwrap();
        let request = Request::new(public, witness, Branch::default(), &policy, &run.proof).unwrap();
        let parts = request.parts().unwrap();
        println!(
            "{rounds} rounds at rate 1/{}: {} cycles, {} committed words, a proof of {} bytes",
            1 << rate.log_inv_rate(),
            run.stats.cycles(),
            run.stats.committed,
            8 * request.proof.len()
        );
        for (i, advice) in parts.advice.iter().enumerate() {
            match program.measure(advice) {
                Ok(stats) => println!("  part {}: {:?}", i + 1, stats.base_counts.values().collect::<Vec<_>>()),
                Err(e) => println!("  part {}: {e}, {:?}", i + 1, program.profile(advice).err()),
            }
        }
    }
}
