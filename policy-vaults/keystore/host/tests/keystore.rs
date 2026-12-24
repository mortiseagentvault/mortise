//! The draft's statement, against branches real nodes gave: what holds is proven, and every forgery is refused.

use keystore::{Bytes32, KeystoreError, PolicyCall, Public, slot_of};
use keystore_host::fixture::{CHAIN_ID, POLICY_ELF, STORE, State, User};
use keystore_host::{
    Branch, Keystore, POLICY_RATE, Parts, Policy, PolicyError, Request, RequestError, Witness, check, commitment,
    heights, outputs, program, sender_commitment, unhex, update_sighash, words32,
};
use leanvm::asm::{Addi, Asm, Ld, Reg};
use leanvm::inside::{Claim, CommittedProgram, Key, Tapes};
use leanvm::{CpuError, HashKind, Program, Prover, Randomness, Region, TreeError, TreeProof};
use stateproof::ProofError;
use std::ops::Range;
use std::sync::Arc;

fn flipped(mut value: Bytes32, bit: usize) -> Bytes32 {
    value[bit / 64] ^= 1 << (bit % 64);
    value
}

/// Every part accepts within the shape it is proven at, its output the one the public parameters and the links give.
fn accept(public: &Public, parts: &Parts) {
    let outputs = outputs(public, &parts.links);
    for (i, advice) in parts.advice.iter().enumerate() {
        program()
            .measure_hidden(advice, &heights())
            .unwrap_or_else(|e| panic!("part {}: {e}", i + 1));
        assert_eq!(program().output_of(advice), Ok(outputs[i]), "part {}", i + 1);
    }
}

/// The native checks and the first part agree on this request.
fn agree(request: &Request) -> Result<PolicyCall, KeystoreError> {
    let policy = request.policy.key().digest();
    let native = check(STORE, &request.public, &request.witness, &policy, &request.branch);
    let run = program().measure_hidden(
        &request.parts().expect("the policy's proof stands").advice[0],
        &heights(),
    );
    assert_eq!(
        native.is_ok(),
        run.is_ok(),
        "the program and the checks disagree: {native:?} {run:?}"
    );
    native
}

/// A request whose policy's proof is for these public parameters, whatever else it says.
fn approved(user: &User, public: Public, witness: Witness, branch: &Branch, second: bool) -> Request {
    let (policy, keys) = user.in_force(if second { [1; 4] } else { [0; 4] });
    // An update takes all three of the second policy's keys.
    let all: Vec<_> = (0..).zip(&user.keys[1..4]).map(|(i, (key, _))| (i, key)).collect();
    let signers = if second && public.sender_policy_hash.is_none() {
        &all
    } else {
        &keys
    };
    let proof = User::approve(&public, policy, signers);
    Request::new(public, witness, branch.clone(), policy, &proof).expect("a plain proof")
}

#[test]
fn slots_are_solidity_s() {
    // `cast index bytes32 0x..01 0`, a mapping at the first slot.
    let mut key = [0u8; 32];
    key[31] = 1;
    let slot = unhex("0xada5013122d395ba3c54772283fb069b10426056ef8ca54750cb9bb552a59e7d");
    assert_eq!(slot_of(&words32(&key)), words32(&slot.try_into().unwrap()));
}

#[test]
fn a_new_user_spends_before_any_setup() {
    // Robinhood Chain as it is: the store's entry is absent, so the policy the key commits to is in force.
    let user = User::new();
    let state = State::live(&user);
    assert_eq!(state.policy_hash, [0; 4]);
    for index in 0..3 {
        let request = user.request(index, &state);
        accept(&request.public, &request.parts().unwrap());
        assert_eq!(agree(&request).unwrap().policy, user.first.digest());
    }
    // The second policy is not the one in force yet.
    let early = approved(
        &user,
        user.spend(0, state.root),
        user.witness(0, [0; 4]),
        &state.branch,
        true,
    );
    assert_eq!(agree(&early), Err(KeystoreError::Policy));
}

#[test]
fn one_update_moves_every_account() {
    let user = User::new();
    let state = State::updated(&user);
    assert_eq!(state.policy_hash, user.second_commitment());
    for index in 0..3 {
        let request = user.request(index, &state);
        accept(&request.public, &request.parts().unwrap());
        assert_eq!(agree(&request).unwrap().policy, user.second.digest());
    }
    // The replaced policy can no longer spend, whether it names the entry or claims there is none.
    let public = user.spend(0, state.root);
    let old = approved(&user, public, user.witness(0, state.policy_hash), &state.branch, false);
    assert_eq!(agree(&old), Err(KeystoreError::Policy));
    let hidden = approved(&user, public, user.witness(0, [0; 4]), &state.branch, false);
    assert_eq!(agree(&hidden), Err(KeystoreError::Stored));
}

#[test]
fn every_forged_input_is_refused() {
    let user = User::new();
    let state = State::updated(&user);
    let honest = user.request(0, &state);
    agree(&honest).expect("the honest request");
    let with = |change: &dyn Fn(&mut Request)| {
        let mut request = honest.clone();
        change(&mut request);
        agree(&request)
    };
    for bit in [0, 77, 255] {
        with(&|r| r.witness.policy_key = flipped(r.witness.policy_key, bit)).expect_err("another key");
        with(&|r| r.witness.secret = flipped(r.witness.secret, bit)).expect_err("another secret");
        with(&|r| r.witness.salt = flipped(r.witness.salt, bit)).expect_err("another salt");
        with(&|r| r.witness.policy_hash = flipped(r.witness.policy_hash, bit)).expect_err("another stored value");
        // Another account's commitment. The policy's proof is not bound to it, so this alone refuses it.
        let account = with(&|r| r.public.sender_policy_hash = r.public.sender_policy_hash.map(|h| flipped(h, bit)));
        assert_eq!(account, Err(KeystoreError::Sender));
        // Another state root, which the policy approved: the branch is not under it.
        let public = Public {
            root: flipped(honest.public.root, bit),
            ..honest.public
        };
        let request = approved(&user, public, honest.witness, &state.branch, true);
        assert_eq!(agree(&request), Err(KeystoreError::Branch(ProofError::Hash)));
    }

    // A byte changed, a node dropped or repeated, in either half of the branch.
    for storage in [false, true] {
        let half = |b: &Branch| {
            if storage {
                b.storage.0.clone()
            } else {
                b.account.0.clone()
            }
        };
        for i in 0..half(&state.branch).len() {
            for change in 0..3 {
                let mut nodes = half(&state.branch);
                match change {
                    0 => *nodes[i].last_mut().unwrap() ^= 1,
                    1 => drop(nodes.remove(i)),
                    _ => nodes.insert(i, nodes[i].clone()),
                }
                with(&|r| {
                    let half = if storage {
                        &mut r.branch.storage.0
                    } else {
                        &mut r.branch.account.0
                    };
                    half.clone_from(&nodes);
                })
                .expect_err("a forged branch");
            }
        }
    }

    // Another chain's branch, a real one, under this root.
    let live = State::live(&user);
    let foreign = approved(&user, honest.public, user.witness(0, [0; 4]), &live.branch, false);
    agree(&foreign).expect_err("another chain's branch");
}

#[test]
fn the_escape_hatch_needs_no_branch() {
    // The key in the clear, and what the store holds there, which the account reads from the current state.
    let user = User::new();
    let none = Branch::default();
    let hash = user.second_commitment();
    let public = Public {
        policy_key_public: Some(user.policy_key()),
        policy_hash_public: Some(hash),
        ..user.spend(1, [0; 4])
    };
    let request = approved(&user, public, user.witness(1, hash), &none, true);
    accept(&public, &request.parts().unwrap());
    assert!(!agree(&request).expect("the stored policy approves").is_update);

    // The store's value decides: with none there, the first policy is in force.
    let empty = Public {
        policy_hash_public: Some([0; 4]),
        ..public
    };
    agree(&approved(&user, empty, user.witness(1, [0; 4]), &none, false)).expect("the first policy approves");
    agree(&approved(&user, empty, user.witness(1, hash), &none, true)).expect_err("a value the store does not hold");
    // One of the pair alone is no statement.
    for public in [
        Public {
            policy_hash_public: None,
            ..public
        },
        Public {
            policy_key_public: None,
            ..public
        },
    ] {
        let request = approved(&user, public, user.witness(1, hash), &none, true);
        assert_eq!(agree(&request), Err(KeystoreError::PublicPair));
    }
    // The hatch opens this account's own key only.
    let other = Public {
        sender_policy_hash: Some(user.sender_policy_hash(2)),
        ..public
    };
    assert_eq!(
        agree(&approved(&user, other, user.witness(1, hash), &none, true)),
        Err(KeystoreError::Sender)
    );
}

/// An update of the user's second policy, back to the first, approved by all three keys: what the store asks to see.
fn update(user: &User) -> Request {
    let hash = user.second_commitment();
    let (key, nonce, new) = (user.policy_key(), 1, commitment(&user.secret, &user.first.digest()));
    let public = Public {
        sender_commitment: sender_commitment(CHAIN_ID, STORE),
        sighash: update_sighash(CHAIN_ID, STORE, &key, nonce, &new),
        root: [0; 4],
        sender_policy_hash: None,
        policy_key_public: Some(user.policy_key()),
        policy_hash_public: Some(hash),
    };
    approved(user, public, user.witness(0, hash), &Branch::default(), true)
}

#[test]
fn an_update_is_no_spend_and_a_spend_no_update() {
    let user = User::new();
    let request = update(&user);
    accept(&request.public, &request.parts().unwrap());
    let call = agree(&request).expect("the policy in force approves");
    assert!(call.is_update);

    // The policy proves which of the two it accepted: its proof for one stands for no other operation.
    let spend = PolicyCall {
        is_update: false,
        ..call
    };
    assert_ne!(call.output(), spend.output());
    let mut spent = request.clone();
    spent.public.sender_policy_hash = Some(user.sender_policy_hash(0));
    spent.parts().expect_err("an update's proof for a spend");
    let mut other = request;
    other.public.sighash = [6; 4];
    other.parts().expect_err("another update");
}

#[test]
fn the_parts_prove_one_operation_together_or_nothing() {
    let user = User::new();
    let state = State::updated(&user);
    let (one, two) = (user.request(0, &state), user.request(1, &state));
    let (parts, others) = (one.parts().unwrap(), two.parts().unwrap());

    // A part of one operation does not give the output another's links ask for.
    let expected = outputs(&one.public, &parts.links);
    for i in 0..3 {
        assert_ne!(
            program().output_of(&others.advice[i]).unwrap(),
            expected[i],
            "part {}",
            i + 1
        );
        // Nor is a part's output any other part's, of the same operation.
        for j in (0..3).filter(|&j| j != i) {
            assert_ne!(expected[i], expected[j]);
        }
    }
    // One operation under other blinds has other links, and the same blind twice does not make two links equal.
    let again = one.clone().with_blinds([[99; 4]; 2]).parts().unwrap().links;
    assert!(again.iter().all(|link| !parts.links.contains(link)) && again[0] != again[1]);
    // Two requests of one operation draw their own.
    let twin = user.request(0, &state);
    assert_eq!((twin.public, twin.proof == one.proof), (one.public, true));
    assert!(
        twin.parts()
            .unwrap()
            .links
            .iter()
            .all(|link| !parts.links.contains(link))
    );

    // Any word of any part's advice changed: the part refuses, or its output is not the one the links give.
    let mut state = 7u64;
    let mut random = |n: usize| {
        state = state
            .wrapping_mul(0x5851_F42D_4C95_7F2D)
            .wrapping_add(0x1405_7B7E_F767_814F);
        (state >> 20) as usize % n
    };
    for (i, expected) in expected.iter().enumerate() {
        for round in 0..60 {
            let mut advice = parts.advice[i].clone();
            // The first words are the part's number, the public parameters, the blinds and the lengths.
            let at = if round < 45 {
                round.min(advice.len() - 1)
            } else {
                random(advice.len())
            };
            advice[at] ^= 1 << random(64);
            let run = program().output_of(&advice);
            assert!(
                run.is_err() || run.is_ok_and(|output| &output != expected),
                "part {}, word {at}",
                i + 1
            );
        }
    }
}

#[test]
fn the_policy_counts_its_signatures() {
    let user = User::new();
    let call = |is_update| PolicyCall {
        policy: user.second.digest(),
        sighash: [3; 4],
        root: [4; 4],
        is_update,
    };
    let signers = |indices: &[u64]| -> Vec<_> { indices.iter().map(|&i| (i, &user.keys[1 + i as usize].0)).collect() };
    let run = |call: &PolicyCall, by: &[(u64, &leansphincs::SecretKey)]| {
        user.second.program().output_of(&user.second.advice(call, by))
    };
    let (spend, update) = (call(false), call(true));

    // Two of three spend, in any pair; all three update.
    for pair in [[0, 1], [0, 2], [1, 2]] {
        assert_eq!(run(&spend, &signers(&pair)).expect("two keys spend"), spend.output());
        run(&update, &signers(&pair)).expect_err("two keys do not update");
    }
    assert_eq!(
        run(&update, &signers(&[0, 1, 2])).expect("three keys update"),
        update.output()
    );

    // One key, one key twice, a key out of order, a key under another's index, and a stranger's.
    run(&spend, &signers(&[1])).expect_err("one key");
    run(&spend, &signers(&[1, 1])).expect_err("one key twice");
    run(&spend, &signers(&[2, 1])).expect_err("out of order");
    run(&spend, &[(0, &user.keys[1].0), (1, &user.keys[3].0)]).expect_err("another key's index");
    run(&spend, &[(0, &user.keys[1].0), (3, &user.keys[0].0)]).expect_err("an index past the keys");

    // Signatures for a spend do not update, nor the reverse.
    let mut advice = user.second.advice(&spend, &signers(&[0, 1, 2]));
    advice[8] = 1;
    user.second
        .program()
        .output_of(&advice)
        .expect_err("a spend's signatures");
}

#[test]
fn a_run_leaves_the_stack_far_from_the_heap() {
    // The heap stops 4 MiB short of RAM's end: a run whose stack stays within that never meets it.
    let user = User::new();
    for advice in user.request(0, &State::updated(&user)).parts().unwrap().advice {
        let room = program().room(&advice).unwrap();
        assert!(room > 5 << 20, "{room} bytes between them");
    }
}

#[test]
fn the_compiled_circuits_are_the_vm_s() {
    let file = include_bytes!("../../program/tapes.bin");
    let words: Vec<u32> = file.as_chunks::<4>().0.iter().map(|b| u32::from_le_bytes(*b)).collect();
    let _checked = Tapes::check(&words);
    assert!(words == Tapes::compile(), "tapes.bin is another version's: build again");
}

/// Where the claim sits in the first part's advice: after the part's number, the public parameters, the blind, the key and its length.
const CLAIM: usize = 1 + Public::WORDS + 4 + Key::WORDS + 1;

/// The words of a list in a part's advice, which start at `at` and follow their number.
fn claimed(advice: &[u64], at: usize) -> Range<usize> {
    at..at + advice[at - 1] as usize
}

/// Put this opening after the claim of the first part's advice, in place of its own.
fn reopen(operation: &mut Vec<u64>, opening: Vec<u64>) {
    let length = claimed(operation, CLAIM).end;
    let old = claimed(operation, length + 1);
    operation[length] = opening.len() as u64;
    operation.splice(old, opening);
}

#[test]
fn a_false_claim_is_settled_by_no_part() {
    // The link is made from the claim the part was shown, so a false one gives a link that holds: the settling must refuse it.
    let user = User::new();
    let request = user.request(0, &State::updated(&user));
    let Parts { advice, .. } = request.parts().unwrap();
    let circuits = 1 + 4 + 1;
    for (part, words, step) in [
        (0, claimed(&advice[0], CLAIM), 1),
        (2, claimed(&advice[2], circuits), 23),
    ] {
        for at in words.step_by(step) {
            let mut forged = advice[part].clone();
            forged[at] ^= 1 << (at % 64);
            assert!(program().output_of(&forged).is_err(), "part {}, word {at}", part + 1);
        }
    }

    // Nor with the key opened anew, at the false claim.
    let words = claimed(&advice[0], CLAIM);
    let mut claim = Claim::from_words(&advice[0][words.clone()]).unwrap();
    claim.value += leanvm::inside::F192::ONE;
    let opening = request.policy.open(&claim).unwrap();
    let mut forged = advice[0].clone();
    forged[words].copy_from_slice(&claim.words());
    reopen(&mut forged, opening);
    program()
        .output_of(&forged)
        .expect_err("an honest opening at a false claim");
}

/// A policy anyone can satisfy, of so many instructions, words of image and words of advice as a logarithm: its output is its advice.
fn accept_all(instructions: usize, image: usize, log_advice: usize) -> Policy {
    let mut asm = Asm::new();
    asm.li(Reg::T0, Region::ADVICE.base());
    for (i, to) in [Reg::A0, Reg::A1, Reg::A2, Reg::A3].into_iter().enumerate() {
        asm.load(Ld, to, 8 * i as i32, Reg::T0);
    }
    asm.exit();
    for i in 0..instructions {
        asm.i(Addi, Reg::T1, Reg::T1, i as i32 % 2000);
    }
    let image: Vec<u64> = (0..image as u64)
        .map(|i| i.wrapping_mul(0x9E37_79B9_7F4A_7C15))
        .collect();
    let log_ram = image.len().max(1).next_power_of_two().ilog2() as usize;
    let program = Program::new(&asm.finish(), Region::TEXT.base(), image, log_ram, log_advice).expect("a program");
    Policy {
        program: Arc::new(CommittedProgram::new(program).expect("one commitment")),
        elf: vec![],
    }
}

/// The request in which this policy, whatever it is, accepts the operation.
fn accepted_by(policy: &Policy, public: Public, witness: Witness, branch: &Branch) -> Request {
    let Public {
        sighash,
        root,
        sender_policy_hash,
        ..
    } = public;
    let call = PolicyCall {
        policy: policy.digest(),
        sighash,
        root,
        is_update: sender_policy_hash.is_none(),
    };
    let proof = Prover::new(POLICY_RATE)
        .prove(policy.program(), &call.output())
        .expect("it accepts")
        .proof;
    Request::new(public, witness, branch.clone(), policy, &proof).expect("a plain proof")
}

#[test]
fn another_policy_s_approval_is_worth_nothing() {
    // Someone who has the user's whole witness, secret included, and a policy of their own that accepts everything.
    let user = User::new();
    let state = State::updated(&user);
    let blinds = [[7; 4], [8; 4]];
    let honest = user.request(0, &state).with_blinds(blinds);
    let own = user.second.program.key();
    // It has the sizes of the user's policy, so nothing but what it is tells its claim from one on the user's.
    let policy = accept_all(5000, 1 << 17, 13);
    let sizes = |key: &Key| key.words()[4..7].to_vec();
    assert_eq!(sizes(policy.program.key()), sizes(own));
    let forged = accepted_by(&policy, honest.public, honest.witness, &state.branch).with_blinds(blinds);
    assert_eq!(agree(&forged), Err(KeystoreError::Policy));

    // The other policy's claim under the user's own key: no opening of the user's program adds up to it.
    let Parts {
        advice: [mut operation, ..],
        links,
    } = forged.parts().unwrap();
    let claim = Claim::from_words(&operation[claimed(&operation, CLAIM)]).unwrap();
    let opening = user
        .second
        .program
        .open(&claim)
        .expect("the claim fits the user's policy");
    assert!(matches!(own.settle(&claim, &opening), Err(CpuError::Constraint(_))));
    operation[CLAIM - 1 - Key::WORDS..CLAIM - 1].copy_from_slice(&own.words());
    reopen(&mut operation, opening);
    program()
        .output_of(&operation)
        .expect_err("the user's key and another's claim");
    // And the part that verified it names the other's program in the link, which the first part's then is not.
    assert_ne!(links[0], honest.parts().unwrap().links[0]);
}

#[test]
fn long_policies_fit_the_shape() {
    // Twenty times past the instructions a statement hashed whole would hold, and a wrapper's worth of constants.
    let user = User::new();
    for policy in [accept_all(100_000, 0, 2), accept_all(1000, 300_000, 2)] {
        let key = commitment(&user.secret, &policy.digest());
        let state = State::deep(&user, key, 10, 10);
        let witness = user.witness(0, state.policy_hash);
        let request = accepted_by(&policy, user.spend(0, state.root), witness, &state.branch);
        agree(&request).expect("the policy in force approves");
        accept(&request.public, &request.parts().unwrap());
    }
}

#[test]
fn deep_tries_fit_the_shape() {
    // Ten full levels are 2^40 keys. Each node past them takes sixteen times the search for a key that shares the user's prefix.
    let user = User::new();
    for (full, sparse) in [(0, 0), (1, 0), (0, 5), (7, 2), (10, 10), (0, 30), (12, 12)] {
        let state = State::deep(&user, user.second_commitment(), full, sparse);
        let request = user.request(0, &state);
        agree(&request).expect("the policy in force approves");
        accept(&request.public, &request.parts().unwrap());
    }
}

#[test]
fn a_public_pair_is_an_alternative_to_the_branch() {
    // The draft takes either: a pair that is not the entry's is read as none, and the branch must then hold.
    let user = User::new();
    let state = State::updated(&user);
    let pair = Public {
        policy_key_public: Some([1; 4]),
        policy_hash_public: Some([2; 4]),
        ..user.spend(0, state.root)
    };
    let witness = user.witness(0, state.policy_hash);
    agree(&approved(&user, pair, witness, &state.branch, true)).expect("the branch holds");
    agree(&approved(&user, pair, witness, &Branch::default(), true)).expect_err("neither holds");
}

#[test]
fn a_threshold_counts_distinct_keys() {
    let user = User::new();
    let [a, b, ..] = &user.keys[..] else { unreachable!() };
    let policy = |keys: &[_], spend, update| Policy::of_keys(POLICY_ELF, keys, spend, update).map(drop);
    policy(&[a.1, b.1], 2, 2).expect("two keys");
    for refused in [
        policy(&[a.1, a.1], 2, 2),
        policy(&[a.1, b.1, a.1], 2, 2),
        policy(&[], 0, 0),
        policy(&[a.1], 0, 1),
        policy(&[a.1], 1, 2),
        policy(&user.keys.iter().cycle().take(9).map(|k| k.1).collect::<Vec<_>>(), 1, 1),
    ] {
        assert!(matches!(refused, Err(PolicyError::Keys)));
    }
}

#[test]
fn an_owner_sees_before_an_update_whether_a_policy_can_be_used() {
    let user = User::new();
    let keystore = Keystore::new();
    keystore
        .check(&user.request(0, &State::updated(&user)))
        .expect("a spend");
    keystore.check(&update(&user)).expect("an update");

    // A zero-knowledge policy's proof is refused as such, and one of another operation before anything is proven.
    let state = State::live(&user);
    let (public, (policy, signers)) = (user.spend(0, state.root), user.in_force([0; 4]));
    let call = PolicyCall {
        policy: policy.digest(),
        sighash: public.sighash,
        root: public.root,
        is_update: false,
    };
    let hidden = Prover::new(POLICY_RATE)
        .zero_knowledge(Randomness::Os)
        .prove(policy.program(), &policy.advice(&call, &signers))
        .expect("the policy accepts");
    let request = Request::new(
        public,
        user.witness(0, [0; 4]),
        state.branch.clone(),
        policy,
        &hidden.proof,
    );
    assert!(matches!(request, Err(RequestError::ZeroKnowledge)));
    let mut other = user.request(0, &state);
    other.public.sighash = [8; 4];
    keystore.check(&other).expect_err("another operation");
}

/// Two minutes and 6 GiB: `cargo test --release -- --ignored`.
#[test]
#[ignore = "proves every part"]
fn one_proof_shows_it_all_and_its_shape_says_nothing() {
    // The keystore pins one shape, so a proof it verifies has that shape: a first spend, one after an update, and an update.
    let user = User::new();
    let keystore = Keystore::new();
    let mut sizes = Vec::new();
    for request in [
        user.request(0, &State::live(&user)),
        user.request(2, &State::updated(&user)),
        update(&user),
    ] {
        let proof = keystore.prove(&request, Randomness::Os).expect("one proof");
        keystore.verify(&request.public, &proof).expect("it verifies");
        sizes.push(proof.root.to_bytes().len());

        // Not for another account, another operation, another root, or as the other of a spend and an update.
        let refused = |change: &dyn Fn(&mut Public)| {
            let mut public = request.public;
            change(&mut public);
            keystore.verify(&public, &proof).expect_err("other public parameters");
        };
        refused(&|p| p.sender_commitment[0] ^= 1);
        refused(&|p| p.sighash[3] ^= 1 << 63);
        refused(&|p| p.root[1] ^= 1);
        refused(&|p| {
            p.sender_policy_hash = if p.sender_policy_hash.is_some() {
                None
            } else {
                Some([1; 4])
            }
        });
        refused(&|p| p.policy_key_public = Some([1; 4]));
        // Nor with other links, or the links exchanged.
        for links in [[proof.links[1], proof.links[0]], [proof.links[0]; 2], [[0; 4]; 2]] {
            let mut forged = proof.clone();
            forged.links = links;
            keystore.verify(&request.public, &forged).expect_err("other links");
        }
        // Its root is over Keccak, and one that says BLAKE2s, which a contract refuses, is refused here too.
        assert_eq!(proof.root.hash(), HashKind::Keccak);
        let mut bytes = proof.root.to_bytes();
        bytes[7] = HashKind::Blake2s.byte();
        let mut blake2s = proof.clone();
        blake2s.root = TreeProof::from_bytes(&bytes).expect("a tree proof");
        assert!(matches!(
            keystore.verify(&request.public, &blake2s),
            Err(TreeError::RootHash {
                expected: HashKind::Keccak,
                got: HashKind::Blake2s
            })
        ));
    }
    println!("sizes: {sizes:?}");
}
