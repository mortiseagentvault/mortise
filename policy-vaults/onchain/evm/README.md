# The root's verifier in plain EVM code

Two contracts verify a keystore proof's root in EVM code:

| Contract | What it does |
| --- | --- |
| `RootCheck` | Runs the root's checks, recorded by leanVM as code, one segment per call. It keeps the hash of the snapshot each segment leaves, and each query batch the run leaves by the hash of its words. |
| `RootSettle` | Settles each batch from its rows: their Merkle paths over Keccak, then the rows' weighted sum. Once a run's checks are done and its batches all settle, its outputs are verified, and `prove` marks the keystore statement of those outputs proven (`isVerified`, as `PolicyStore` reads it). |

## How the checks become code

The checks are not written again by hand. leanVM, with `../../leanvm.patch`, records them (`RootKey::program`) by running the same Rust code
(`RootKey::root_checks`, `RootKey::opening_checks`) over a verifier whose every value carries a number, so each operation
becomes one op of a straight-line program. Chains of products are then fused into single ops, and the program is cut
into segments that each fit a transaction (`RootProgram::bytecode`).

`RootCheck` is deployed with one hash over its code and every number it runs the code with: the keccak of the code,
then the registers, the statement's words, the values and the segments' starts (`Bytecode::deployment_hash`). The
constructor recomputes it from the chunks and the numbers given, and keeps it as `deploymentHash`. The code holds the
key's constants (its setup's root, its sessions and the key's words in the opening's instance), so that hash names the
key and how its code runs. `evm.rs` writes it in `meta.json` as `deployment_hash`, from an honest root of the key and
its segment budget (26M gas unless given): another budget cuts the code elsewhere and gives another hash.

`deploymentHash()` alone does not prove a deployment. Other initcode can create a contract with the same runtime code,
immutables included, over storage of its choosing: for `RootCheck`, `chunks`, `starts` and the runs (`state`,
`nextSegment`, `batchCount`, `batchHash`, `outputsOf`); for `RootSettle`, `verified`, `settled` and `settledCount`. So
before relying on a pair of contracts, check how both were created: each one's creation (its transaction, or the
internal CREATE if a factory made it), with `RootCheck`'s creation code and constructor arguments, which give
`deployment_hash`, and `RootSettle`'s, which name that `RootCheck`. Recomputing the hash from `RootCheck`'s public
state (the code at each `chunks(i)` after its first byte, `starts(i)`, `registers()`, `statement()`, `values()`) is a
cross-check only: it cannot see runs written by other initcode.

The recording is checked three ways in the patch's tests (`rec::tree::tests::a_root_s_program_is_its_checks`):

- two different roots of one key record the same program;
- the program, the code in segments and the code in one segment agree with `RootKey::check`, and leave the same batches,
  on the honest words and on words changed in every part (a sample, not every word);
- a recorded value cannot be compared but through `ensure_eq`, which records the equality: any other comparison panics.

## Calls

| Call | |
| --- | --- |
| `RootCheck.start(first, messages, sums)` | The first segment. `first` is the outputs, the statement's words and the values the opening starts with. |
| `RootCheck.step(firstHash, snapshot, messages, sums)` | Each later segment, from the snapshot the last one left. |
| `RootSettle.settle(run, index, batch, rows)` | One batch, in any order, at any time after its segment ran. |
| `RootSettle.settleMany(run, indices, batches, rows)` | Several batches in one call. A batch settled already, by anyone, is passed over. |
| `RootSettle.finish(run)` | Marks the outputs verified once the run is done and every batch settled, if no settle did. |
| `RootSettle.verified(outputsHash)` | Whether a root of these outputs holds. |
| `RootSettle.prove(publicWords, links)` | Marks the statement of these public words proven, once a root of their outputs holds. |

Each call takes exactly the message words and sums its segment reads. A run belongs to its sender, so no one else can
change or stop it. The transcript binds every message: a later segment's messages come after the challenges before
them, as in the proof itself. The values the opening starts with are read by the first segment and again as the
opening's first messages, and the program states that the two are equal.

## Measured on the real keystore proof (`fixture/`, from `../fixture`)

| | Gas |
| --- | --- |
| Segment 0 | 21.5M |
| Segment 1 | 18.6M |
| Segment 2 | 24.7M |
| Segment 3 | 19.1M |
| Segment 4 | 11.5M |
| 14 batches | 35.9M, the largest 7.0M |
| The same in `settleMany` | 36.5M in 5 calls, the largest 10.1M |
| `prove` | 0.3M |
| In all | 132.2M before calldata, in 11 calls: 5 segments, 5 `settleMany`, `prove` |

Execution gas in Foundry's EVM (Cancun), solc 0.8.28, via IR, 50,000 optimizer runs. Arbitrum caps a transaction at
32M gas of child-chain execution, the parent chain's data cost apart; the largest segment, 24.7M, carries about 44 KB of
calldata on top. Robinhood Chain's own limits, read from the chain on 24 December 2026 (ArbOS 61): 32M gas a
transaction and 32M a block.

`RootCheck` is 24,283 bytes, 293 under the limit of EIP-170.

## Tests

| Test | |
| --- | --- |
| `test_an_honest_root_leaves_its_batches` | The five segments of the real proof, and the batches they leave. |
| `test_changed_calls_are_what_the_code_makes_of_them` | 94 runs with one word changed in the first inputs, a segment's messages or sums, or a snapshot: each refuses at the call the Rust code refuses at. |
| `test_every_batch_settles_and_the_outputs_are_verified` | All 14 batches, then the outputs. |
| `test_changed_rows_are_what_the_batch_makes_of_them` | 84 changed rows, each refused as `Batch::settle` refuses it. |
| `test_a_second_proof_of_the_key_verifies` | A second proof of the same key (`fixture2/`), for another statement, verified by the same contracts. |
| `test_a_deployment_not_of_the_key_is_refused` | Other code, or the same code with other registers, statement, values or starts; malformed segments, register counts and chunks. |
| `test_the_key_s_code_runs_only_with_its_numbers` | The key's code under its own hash with one register too few, other statement and value counts, or two segments merged. |
| `OpVectors.t.sol` | 45 programs of single ops on random and corner values (`fixture-ops/`), each against the Rust code's run: the registers and transcript saved, the batches, the outputs, or the error and the op that refuses. Six carry a transcript across a cut: after one to four challenges, and with a message or a root as the first op after it. |
| `test_a_test_runs_on_after_a_creation_it_expects_to_revert` | Guards `dynamic_test_linking = false` in `foundry.toml`: with forge's default, a `new` expected to revert would end its test as a pass and skip the rest. |
| `Adversarial.t.sol` | Segments out of order, twice or by another sender, and settleMany passing over batches settled first. |
| `OpGas.t.sol` | Each op's gas. |

`keystore/host/src/bin/evm.rs` writes `fixture/` from `../fixture`: `evm ../fixture fixture`. The op vectors come from
leanVM: `OP_VECTORS=<onchain/evm/fixture-ops> cargo test --release -p leanvm --lib -- op_vectors`.
