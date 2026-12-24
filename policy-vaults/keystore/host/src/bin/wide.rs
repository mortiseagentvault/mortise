//! How the program's cost grows with the policy's program, its proof at rate `2^-log`:
//! wide <log> <instructions> <words of image> <log of its RAM> <log of its advice>
use keystore::{PolicyCall, Public, keccak_pair};
use keystore_host::fixture::User;
use keystore_host::{Branch, Policy, Request, commitment};
use leanvm::asm::{Addi, Asm, Ld, Reg};
use leanvm::inside::CommittedProgram;
use leanvm::{Program, Prover, Rate, Region};
use std::sync::Arc;
use std::time::Instant;

fn main() {
    let [log, instructions, image, log_ram, log_advice] =
        std::array::from_fn(|i| std::env::args().nth(i + 1).unwrap().parse::<usize>().unwrap());
    // It accepts every operation: its output is its advice. Its other instructions never run.
    let mut asm = Asm::new();
    asm.li(Reg::T0, Region::ADVICE.base());
    for (i, to) in [Reg::A0, Reg::A1, Reg::A2, Reg::A3].into_iter().enumerate() {
        asm.load(Ld, to, 8 * i as i32, Reg::T0);
    }
    asm.exit();
    for i in 0..instructions {
        asm.i(Addi, Reg::T1, Reg::T1, i as i32 % 2000);
    }
    let image = (0..image as u64)
        .map(|i| i.wrapping_mul(0x9E37_79B9_7F4A_7C15))
        .collect();
    let program = Program::new(&asm.finish(), Region::TEXT.base(), image, log_ram, log_advice).expect("a program");
    let t = Instant::now();
    let policy = Policy {
        program: Arc::new(CommittedProgram::new(program).expect("one commitment")),
        elf: vec![],
    };
    println!("its key: {:?}", t.elapsed());

    let user = User::new();
    let key = commitment(&user.secret, &policy.digest());
    let mut witness = user.witness(0, [0; 4]);
    witness.policy_key = key;
    let public = Public {
        sender_policy_hash: Some(keccak_pair(&witness.salt, &key)),
        policy_key_public: Some(key),
        policy_hash_public: Some([0; 4]),
        ..user.spend(0, [0; 4])
    };
    let call = PolicyCall {
        policy: policy.digest(),
        sighash: public.sighash,
        root: public.root,
        is_update: false,
    };
    let run = Prover::new(Rate::new(log as u8).unwrap())
        .prove(policy.program(), &call.output())
        .unwrap();
    let request = Request::new(public, witness, Branch::default(), &policy, &run.proof).unwrap();
    let t = Instant::now();
    let parts = request.parts().unwrap();
    println!(
        "{} committed words, a proof of {} bytes; the parts' advice: {:?}",
        run.stats.committed,
        8 * request.proof.len(),
        t.elapsed()
    );
    let program = keystore_host::program();
    for (i, advice) in parts.advice.iter().enumerate().take(2) {
        match program.measure(advice) {
            Ok(stats) => println!("  part {}: {:?}", i + 1, stats.base_counts.values().collect::<Vec<_>>()),
            Err(e) => println!("  part {}: {e}, {:?}", i + 1, program.profile(advice).err()),
        }
    }
}
