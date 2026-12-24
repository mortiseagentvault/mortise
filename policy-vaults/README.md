# Policy vaults

A policy vault is a Mortise vault whose key is a policy kept in one private store, after the draft ERC "Private
Policy Keystore" ([ethereum/ERCs#2413](https://github.com/ethereum/ERCs/pull/2413)) and
[Private account abstraction](https://ethresear.ch/t/private-account-abstraction/26517). The draft checks its proof
inside a frame transaction; here the accounts are ERC-4337 accounts, so the proof is verified on chain beforehand
and the vault reads the result. One update replaces a policy for every vault that follows it.

The policy's keys are leanSPHINCS, a hash-based signature scheme, and the proof that carries their signatures is a
hash-based leanVM proof, so no approval of a policy vault rests on an elliptic-curve signature.

| | |
|---|---|
| Key | The owner makes a policy and a secret. The policy's key is `KECCAK256(secret, policy)`, and a vault holds `KECCAK256(salt, key)`. A wallet gives each vault a salt of its own (the draft's `KECCAK256(secret, index)`), so no two vaults hold the same value and the chain does not show which share a policy |
| Policy | A program run in leanVM. The default one is a threshold of leanSPHINCS keys to spend and another threshold of them to replace the policy. Every proof opens the policy's commitment with the owner's secret, so a wallet keeps the secret with the vaults |
| Proof | One leanVM tree over three zero-knowledge proofs of the keystore program, tied by hiding links: the operation and its public parameters, the policy's proof, and that proof's claims on the VM's circuits |
| Verifier | `RootCheck` runs the tree's root checks, recorded by leanVM as EVM code, one segment per transaction; `RootSettle` settles the query batches they leave over Keccak Merkle paths and marks the statement proven |
| Store | `PolicyStore` keeps the commitment to the policy in force at each key. Only that policy can replace it. It has no owner, and it lives at the address the program holds |
| Vault key | `MortisePolicyKey`, an ERC-7579 validator and the vault's only module: an operation runs once its statement is proven under a state root at most 768 seconds old, the block's header coming with the operation and its hash from the history contract |
| Escape hatch | Without a state proof, the operation names the key and the vault reads the store itself. Such a spend shows which key the vault follows, so a wallet keeps it for when no state proof can be had |

An approval can pay and call any other contract. It cannot install or remove a module, call the vault, Safe7579 or
the key, or run code in the vault's place: the draft forbids a proof to change an account's key, code or delegation.
Every approval is an operation the policy proves, so a policy vault signs no off-chain messages. After the policy is
replaced, an operation the old one approved under a root from before the change stays valid until that root is 768
seconds old.

Validation reads storage outside the vault (the verifier's record of proven statements, the history contract's block
hashes, the store's entry for the escape hatch), so a wallet sends operations to the EntryPoint's `handleOps`, which
any address can call, or to a bundler that accepts those reads. It sends proofs, operations and updates from addresses
with no other link to the owner, and reads the state proof of a key's entry from a node of its own, or asks for many
entries at once, so no node learns which key is the owner's. `keystore/host` is the Rust library an owner's prover
builds on.

## Deployed on Robinhood Chain

Chain id 4663. Each contract is verified on [Sourcify](https://sourcify.dev), creation and runtime code alike, and
none has an owner or an upgrade path.

| Contract | Role | Address |
|---|---|---|
| RootCheck | Runs the root checks of a keystore proof, segment by segment | [`0xC70A3D2614eb3815A24DD1A12E048CD0267468c1`](https://robinhoodchain.blockscout.com/address/0xC70A3D2614eb3815A24DD1A12E048CD0267468c1) |
| RootSettle | Settles each query batch and marks keystore statements proven | [`0x802b205AA6111384CBf7C543AcE03490107a4927`](https://robinhoodchain.blockscout.com/address/0x802b205AA6111384CBf7C543AcE03490107a4927) |
| PolicyStore | The policy in force at each key | [`0xDa0bf42bf807cb09Ad50ee9f25aa2FB11cbA4d65`](https://robinhoodchain.blockscout.com/address/0xDa0bf42bf807cb09Ad50ee9f25aa2FB11cbA4d65) |
| MortisePolicyKey | The key of every policy vault | [`0x46E3249bF0939Ce587C4c339f63448f5aA9298bb`](https://robinhoodchain.blockscout.com/address/0x46E3249bF0939Ce587C4c339f63448f5aA9298bb) |
| MortisePolicySetup | Sets up a vault with that key and no other module | [`0x4782fF1d0Ee5cBB5081B8e863C8ea9952F449f98`](https://robinhoodchain.blockscout.com/address/0x4782fF1d0Ee5cBB5081B8e863C8ea9952F449f98) |
| MortiseFactory (policy vaults) | Creates policy vaults; the same source as `MortiseFactory` | [`0x58Cc78ea3baB5fDDEeb67d82bC831B899B858Dca`](https://robinhoodchain.blockscout.com/address/0x58Cc78ea3baB5fDDEeb67d82bC831B899B858Dca) |

`RootCheck` reads its code from 17 chunks deployed with it, and its constructor recomputes the deployment hash
`0xad071e6d0e6c120bb212686ced80278618a8ee540c866c73f27320e649d36e7f` from them: the hash of that code and every
number it runs with, which names the key of the keystore program. The store was created by the first transaction of
`0x6C97480FAac0b454534d7350fE83bD91Ae7CcEDc`, so its address depends on no code. The contracts went live in blocks
145589875 to 145589993. [`../deployments/4663.json`](../deployments/4663.json)
records every address, chunk and transaction under `policyVaults`.

## Proven on mainnet

The whole life of two vaults ran on Robinhood Chain mainnet with real proofs. Each proof reached the verifier in 14
transactions, every one within the chain's limit of 32M gas: 5 segments, 8 calls settling its 14 batches, and
`prove`. The operations went to the EntryPoint's `handleOps` from an ordinary account. The refusals, and the old
root's operation inside its window, were checked by simulating each operation on mainnet state.

| Run | What happened |
|---|---|
| Spend | Vault [`0x8f4C…D77a`](https://robinhoodchain.blockscout.com/address/0x8f4C51184595a1DFBA6bD3dbeb13B785C0FBD77a), created by its first operation, paid 0.00001 ETH under a policy of one leanSPHINCS key, 254 seconds after the block whose state root its proof read ([tx](https://robinhoodchain.blockscout.com/tx/0x642f92ff4094cd8a7c4475732f0bceeec9c3bf4e28029c1bbe2a6c58d5cff599)). Before its proof the operation was refused, and so were the same proof with another amount, with the escape hatch's statement, under another block's root or with no header, and the same operation again |
| Policy replaced | The first policy approved a two-of-three policy of three other keys. The store refused the update before its proof, and refused another commitment or zero under the same approval; after the proof ([tx](https://robinhoodchain.blockscout.com/tx/0xe90a823f2cc38b26b79cd362f43f013d91a1e8b5a2d88cfea96bf96bafd8270d)) it took the new policy ([tx](https://robinhoodchain.blockscout.com/tx/0xab865417aee0fef7330a618adfbb4e2bcb0b1205d05f044c7c07d766815f42b9)) and refused the same approval again |
| A root's window | An operation approved by the first policy under a root from before the change still validated 251 seconds after that root's block, and the EntryPoint refused it as expired 1,477 seconds after it, once the root's 768 seconds had passed |
| Second vault | Vault [`0xEBA9…A5E9`](https://robinhoodchain.blockscout.com/address/0xEBA9713F3c019663256388870e97BE23Cf0EA5E9), created under the new policy, paid 0.00003 ETH with two of its three keys ([tx](https://robinhoodchain.blockscout.com/tx/0x26a4360e355b52c683f868ca3d4e5b393ef6aea25bd75e9262e7b0873dc387e5)) |
| Escape hatch | The first vault paid 0.000001 ETH under the new policy with its key named in the operation and the store read directly ([tx](https://robinhoodchain.blockscout.com/tx/0xdc893539f5a6ddf491148dd30ad4ba29fa8ca83b1dac5477d76e457c35b2b6d4)); the same operation with no key was refused |

Both vaults belong to the test user of `keystore/host/src/fixture.rs`, whose keys are in this repository, so anyone can
prove operations for them, and `contracts/e2e.py` runs the same life on a local chain.

## Layout

| Path | What it is |
|---|---|
| [`keystore/`](keystore) | The keystore program, its policies and the owner's side: the statement check by check, the proof, the tests and the tools |
| [`contracts/`](contracts) | `PolicyStore`, `MortisePolicyKey`, `MortisePolicySetup` and their tests, with `e2e.py`, a vault's whole life on a local chain with real proofs |
| [`onchain/evm/`](onchain/evm) | `RootCheck` and `RootSettle`, the root's verifier in EVM code, with the real proof's fixtures and their tests |
| `onchain/fixture/` | The real keystore proof the verifier's fixtures are written from |
| `leanvm.patch`, `setup-leanvm.sh` | leanVM at commit [`1eae8a98`](https://github.com/leanEthereum/leanVM/tree/1eae8a98e5d347c51e921e7f486bbf07c272c85c) and the patch over it: the verifier that runs in the VM (`inside`), the fixed heights, Keccak for the last layer of a root a contract verifies, and the root's checks recorded as EVM code |

## Build and test

Rust 1.97.0 with `rust-src` (`rustup toolchain install 1.97.0 --component rust-src`), Foundry with solc 0.8.28, and
Python 3 with `pycryptodome`. The contracts build on the repository's own `lib/` submodules, so clone it with
`--recursive`.

```bash
cd policy-vaults
./setup-leanvm.sh
(cd contracts && forge test)
(cd onchain/evm && forge test)
(cd keystore/host && cargo test --release)
(cd keystore/host && cargo build --release) && python3 contracts/e2e.py
```

`setup-leanvm.sh` fetches leanVM at its commit and applies the patch. `forge test` runs the vault contracts on the live
chain's own code of Safe, Safe7579, the EntryPoint and the history contract, and the verifier on the real proof.
`cargo test --release` checks the statement, the policies and the program, and `-- --ignored` proves three operations
whole. `e2e.py` runs the same life on a local chain: a first spend that creates the vault, the policy replaced, a
second vault obeying the new one, the old policy's root expiring and the escape hatch, each proof brought to the
verifier in transactions of at most 32M gas. The prover needs about 6.5 GiB of memory a proof.

The guests build reproducibly. `keystore/build.sh` compiles them from a copy of the sources at one fixed place and
remaps every path the compiler would record, so the same sources and rustc 1.97.0 give the same ELFs byte for byte,
whatever the folder, Cargo home or toolchain location. `keystore/elf/program.elf`, sha256 `f436f3529ad46c491cd004982cd06db8f8ca6c4e750b0c1ca7f32608f01d64d4`,
is the program the live verifier's deployment hash commits to: `build.sh` rebuilds it and checks it against that file.
