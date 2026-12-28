//! What a spend proves, what it refuses, and what it keeps to itself.

use credit::{Refused, verify};
use credit_host::{
    CLOSE, HEIGHTS, Hash, Note, Pool, Public, REQUEST, SecretKey, Tree, Witness, advice, key_gen, output, program,
    prove, proves, seed, words,
};
use leanvm::{Heights, Prover, Randomness, Rate};
use leanvm_guest::as_words_unchecked;

const NOW: u64 = 1_798_000_000;
const CAP: u64 = 2_000_000;
const MASTER: Hash = [7, 11, 13, 17];
const DOMAIN: Hash = [1, 2, 3, 4];

struct World {
    pool: Pool,
    key: SecretKey,
    tree: Tree,
    note: Note,
}

/// The fifth note of eight, after some sessions.
fn after(spends: u64) -> World {
    let (key, server) = key_gen([1; 32]);
    let pool = Pool { domain: DOMAIN, server, cap: CAP, window: 3 * 86_400 };
    let mut tree = Tree::default();
    let notes: Vec<_> = (0..8)
        .map(|index| {
            let note = Note::new(
                seed(&MASTER, &DOMAIN, &[index, 0, 0, 9], index),
                DOMAIN,
                [index, 0, 0, 9],
                25_000_000,
                1_800_000_000,
                index,
            );
            tree.push(note.leaf());
            note
        })
        .collect();
    let mut world = World { pool, key, tree, note: notes[5].clone() };
    (0..spends).for_each(|k| world.session(100_000 + k));
    world
}

impl World {
    fn request(&self) -> (Public, Witness) {
        self.note.request(&self.tree, &self.pool, NOW)
    }

    fn close(&self) -> (Public, Witness) {
        self.note.close(&self.tree, &self.pool)
    }

    fn session(&mut self, cost: u64) {
        let (public, witness) = self.request();
        assert_eq!(verify(&public, &witness), Ok(()));
        let signed = credit::signed(&DOMAIN, &public.next_state, cost);
        assert!(self.note.settle(&self.pool, cost, self.key.sign(&signed).unwrap()));
    }
}

/// Whether the program runs to its end on a spend.
fn runs(public: &Public, witness: &Witness) -> bool {
    program().output_of(&advice(public, witness)).is_ok_and(|out| {
        assert_eq!(out, output(public));
        true
    })
}

#[test]
fn a_note_is_spent_to_its_end_and_closed() {
    let mut world = after(0);
    let mut left = world.note.deposit;
    for cost in [CAP, 0, 10_000, CAP, 700_000] {
        let (public, witness) = world.request();
        assert!(runs(&public, &witness));
        world.session(cost);
        left -= cost;
        assert_eq!(world.note.left(), left);
    }
    let (public, witness) = world.close();
    assert!(runs(&public, &witness));
    assert_eq!((public.closing_leaf, public.closing_amount), (world.note.leaf(), left));
    assert_eq!((public.next_state, public.until), ([0; 4], 0));
}

#[test]
fn a_first_spend_is_the_deposit() {
    let world = after(0);
    let (public, mut witness) = world.request();
    witness.amount += 1;
    assert_eq!(verify(&public, &witness), Err(Refused::Start));
    let (public, mut witness) = world.request();
    witness.next_nullifier[0] ^= 1;
    assert_eq!(verify(&public, &witness), Err(Refused::Start));
}

/// The server's word is on one cost: the note holds no other, and no signature of another state.
#[test]
fn a_note_takes_the_servers_signature_alone() {
    let mut world = after(2);
    let (public, _) = world.request();
    let signature = world.key.sign(&credit::signed(&DOMAIN, &public.next_state, 30_000)).unwrap();
    let held = world.note.opening();
    assert!(!world.note.clone().settle(&world.pool, 20_000, signature.clone()));
    assert!(!after(1).note.settle(&world.pool, 30_000, signature.clone()));
    let past = world.key.sign(&credit::signed(&DOMAIN, &public.next_state, CAP + 1)).unwrap();
    assert!(!world.note.settle(&world.pool, CAP + 1, past));
    assert_eq!(world.note.opening(), held);
    assert!(world.note.settle(&world.pool, 30_000, signature));
}

/// Each rule, broken alone.
#[test]
fn every_rule_is_held() {
    let world = after(2);
    let honest = world.request();
    let refused = |rule: Refused, change: &dyn Fn(&mut Public, &mut Witness)| {
        let (mut public, mut witness) = honest.clone();
        change(&mut public, &mut witness);
        assert_eq!(verify(&public, &witness), Err(rule));
        assert!(!runs(&public, &witness), "{rule:?}");
    };
    refused(Refused::Kind, &|p, _| p.kind = 3);
    refused(Refused::Kind, &|_, w| w.first = 2);
    refused(Refused::Index, &|_, w| w.index += 1 << 20);
    refused(Refused::Membership, &|_, w| w.deposit += 1);
    refused(Refused::Membership, &|p, _| p.root[3] ^= 1);
    refused(Refused::Start, &|_, w| w.first = 1);
    refused(Refused::Key, &|_, w| {
        // A key of the owner's own, which signs what it likes.
        let (_, first) = after(0).request();
        (w.key, w.signature) = (first.key, first.signature);
    });
    refused(Refused::Signature, &|_, w| w.amount += 1);
    refused(Refused::Signature, &|_, w| w.cost -= 1);
    refused(Refused::Signature, &|p, _| p.nullifier[0] ^= 1);
    refused(Refused::Signature, &|_, w| w.signature.randomizer[0] ^= 1);
    refused(Refused::Bound, &|p, w| p.bound = w.amount - w.cost + 1);
    refused(Refused::Expired, &|p, w| p.until = w.expiry + 1);
    refused(Refused::NextState, &|p, _| p.next_state[1] ^= 1);
    refused(Refused::NextState, &|_, w| w.after_next[2] ^= 1);
    refused(Refused::Closing, &|p, w| p.closing_amount = w.amount);
    refused(Refused::Closing, &|p, _| (p.kind, p.next_state) = (CLOSE, [0; 4]));
    // A close that leaves a state to spend, and a request that leaves none.
    refused(Refused::NextState, &|p, w| {
        (p.kind, p.closing_leaf, p.closing_amount) = (CLOSE, world.note.leaf(), w.amount - w.cost);
    });
    refused(Refused::NextState, &|p, _| p.next_state = [0; 4]);
}

/// Every word of the witness is bound: changed alone, it breaks a rule, but for the four of the start's blind, which a
/// spend after the first does not read.
#[test]
fn no_word_of_the_witness_is_free() {
    let (public, witness) = after(3).request();
    let honest = advice(&public, &witness);
    let from = size_of::<Public>() / 8;
    let free: Vec<_> = (from..honest.len())
        .filter(|&at| {
            let mut words = honest.clone();
            words[at] ^= 1;
            program().output_of(&words).is_ok()
        })
        .collect();
    let blind = from + 4 + 4 + 3 + 4 * 20 + 1;
    assert_eq!(free, (blind..blind + 4).collect::<Vec<_>>());
}

#[test]
fn a_proof_is_of_its_statement_alone() {
    let (public, witness) = after(1).request();
    let proof = prove(&public, &witness).unwrap();
    assert!(proves(&public, &proof));
    // SAFETY: `Public` is words.
    for at in 0..unsafe { as_words_unchecked(&public) }.len() {
        let mut bytes = credit_host::to_bytes(&public);
        bytes[8 * at] ^= 1;
        assert!(!proves(&credit_host::from_bytes(&bytes).unwrap(), &proof), "word {at}");
    }
    assert!(!proves(&public, &proof[..proof.len() - 8]));
    assert!(!proves(&public, &[]));
}

/// Every spend is proven at one shape, so the shape says nothing of it. A proof's size moves only with the paths its
/// random queries share.
#[test]
fn the_shape_says_nothing() {
    let prover = Prover::new(Rate::MAX).at_heights(Heights::new(HEIGHTS)).zero_knowledge(Randomness::Os);
    for spends in [0, 1, 6] {
        let world = after(spends);
        for (public, witness) in [world.request(), world.close()] {
            let run = prover.prove(program(), &advice(&public, &witness)).expect("it fits the heights");
            let rows: Vec<usize> = run.stats.counts.values().copied().collect();
            assert_eq!(rows, HEIGHTS.map(|height| 1 << height));
        }
    }
}

/// Everyone names the same time within an hour, and the server takes it from the first second to the last.
#[test]
fn the_time_a_request_names() {
    let pool = after(0).pool;
    let hour = 1_798_002_000;
    for asked in [hour, hour + 1, hour + 1800, hour + 3539] {
        let until = pool.until(asked);
        assert_eq!(until, hour + 3600 + pool.window);
        for read in [asked, asked + 60] {
            assert!(pool.takes(until, read));
        }
        assert!(!pool.takes(until - 3600, asked + 1), "less than the window");
    }
    assert!(!pool.takes(pool.until(hour) + 1, hour), "a time of one's own");
    assert!(!pool.takes(pool.until(hour) + 3 * 3600, hour), "far off");
}

/// The tree, against one that hashes every node.
#[test]
fn the_tree() {
    let leaf = |k: u64| words([k as u8 + 1; 32]);
    for count in [0, 1, 2, 3, 7, 8, 9, 33] {
        let mut tree = Tree::default();
        (0..count).for_each(|k| _ = tree.push(leaf(k)));
        let mut level: Vec<_> = (0..64).map(|k| if k < count { leaf(k) } else { [0; 4] }).collect();
        let mut empty = [0; 4];
        for _ in 0..20 {
            level = level.chunks(2).map(|pair| credit::node(&pair[0], pair.get(1).unwrap_or(&empty))).collect();
            empty = credit::node(&empty, &empty);
        }
        assert_eq!(tree.root(), level[0], "{count} leaves");
        for index in 0..count {
            let path = tree.path(index).iter().enumerate().fold(leaf(index), |at, (level, sibling)| {
                if index >> level & 1 == 1 { credit::node(sibling, &at) } else { credit::node(&at, sibling) }
            });
            assert_eq!(path, tree.root());
        }
    }
}

#[test]
fn a_request_is_not_a_close() {
    let world = after(1);
    let ((request, _), (close, _)) = (world.request(), world.close());
    assert_eq!((request.kind, close.kind), (REQUEST, CLOSE));
    assert_eq!((request.closing_amount, request.closing_leaf), (0, [0; 4]));
}
