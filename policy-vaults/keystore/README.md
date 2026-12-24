# The policy keystore's program

The program of the draft ERC "Private Policy Keystore" ([ethereum/ERCs#2413](https://github.com/ethereum/ERCs/pull/2413)),
for Robinhood Chain.

| Directory | What it is |
| --- | --- |
| `keystore/` | The draft's statement, check by check: public and private parameters, commitments, the branch. |
| `program/` | What is proven: the statement, and a verifier of the policy's own proof, in three parts tied by hiding links. |
| `policy/` | The default policy: a threshold of leanSPHINCS keys to spend, another to replace the policy. |
| `long-policy/` | A policy whose run is as long as asked, to measure how the program's cost grows. |
| `host/` | The owner's side: policies, requests, the one proof and its verifier; and the tests. |
| `../leanvm/` | leanVM's zero-knowledge branch at [1eae8a98](https://github.com/leanEthereum/leanVM/tree/1eae8a98e5d347c51e921e7f486bbf07c272c85c), with `../leanvm.patch`: `inside`, a verifier that runs in the VM, fixed heights, Keccak for the last layer of a root a contract verifies, and the root's checks recorded as EVM code. `../setup-leanvm.sh` puts it there. |

`build.sh` builds the guests and checks them against `elf/`, byte for byte, from any folder, Cargo home or toolchain
location with rustc 1.97.0: it builds a copy of the sources at one fixed place and remaps every path the compiler
records. After a change to a guest, `UPDATE=1 build.sh <guest>` writes the new ELF. `elf/program.elf` is the program the live
verifier was made from, and the host proves with it.
After a change to leanVM's circuits, `host/src/bin/tapes.rs` writes `program/tapes.bin` first. `cargo test --release`
in `host/` runs the statement's checks, and with `-- --ignored` proves three operations whole; the key's, the
opening's and the trie's own tests are leanVM's crates'.
`store-address` is the store's address on Robinhood Chain. The program holds that address and the store's verifier holds
the program's digest, so the address must not depend on the store's code: the store is created by the first transaction
of a fresh account.

## What a verifier checks

`Keystore::verify` takes the draft's six public parameters, two links and one proof. The proof is a leanVM tree over
three zero-knowledge proofs of this program, in this order, whose outputs are the digests of:

| Part | Commits to |
| --- | --- |
| 1, operation | `1`, the public parameters (27 words), the first link |
| 2, signature | `2`, the first link, the second link |
| 3, circuits | `3`, the second link |

All three must be checked, in order, with the same links and at the fixed shape. Part 1 alone shows no approval. The
links come with the proof; every public parameter comes from the chain's state and the transaction, as the draft says.

## What `policy` is

The draft leaves the leanVM program hash open. Here it is the digest of the program's key: leanVM's own digest of the
program, its sizes and addresses, and the root of a commitment to its bytecode and image. The prover opens that
commitment where the policy's proof needs it, so the cost grows with the logarithm of the policy's length alone.

The digest is as good as whoever computed it. An owner computes it from the program (`Policy::digest`), or checks a key
against the program (`Key::is_of`). The digest inside a key's header proves nothing by itself.

A key means what this version of leanVM's commitment makes it mean: the rate, the opening's parameters and the layout
behind it must never change for a store in use. A test pins a key.

## What the fixed shape holds

| | Tested or measured |
| --- | --- |
| State trie and store | Ten full levels each (2^40 keys) and ten more nodes on each path |
| Policy program | 100,000 instructions in the tests, 900,000 measured |
| Policy proof, rate 1/16 | 2^25 committed words measured |

These are the sizes the tests and measurements cover. For a given policy and state, `Keystore::check` says whether a
spend fits the shape.

The store has no owner and no override: from an update on, the vaults at a key spend only through the policy set
there. So before setting it, the owner runs `Keystore::check` on a spend and an update under it.

The policy's keys sign the operation's hash and whether it is an update, not the state root: one signature can be
proven again under a newer root.

## Tools

| Binary | |
| --- | --- |
| `measure [directory]` | Each part's cycles and committed size, and its cycles per instruction in the directory. |
| `prove [first or second]` | A spend, proven whole and verified. |
| `deep`, `long`, `wide` | The parts' rows as the tries, the policy's run and the policy's program grow. |
| `slots`, `capture.py` | New branches from a chain, after a change to the policy's program. |
