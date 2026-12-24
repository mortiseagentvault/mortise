# Policy vaults

The contracts of vaults whose key is a policy kept in one store, after the draft ERC "Private Policy Keystore"
([ethereum/ERCs#2413](https://github.com/ethereum/ERCs/pull/2413)). [`../README.md`](../README.md) describes the
whole system and its deployment.

| Contract | |
| --- | --- |
| `PolicyStore` | The draft's store: the policy in force at each key, which only that policy can replace. No owner, and only at the address the program holds. |
| `MortisePolicyKey` | The vault's key, an ERC-7579 validator: a spend runs once the policy in force approved it. |
| `MortisePolicySetup` | Makes a vault with that key and no other module. |
| `PolicyStatement`, `RecentRoot` | The proof's public parameters, and the state root of a recent block. |

`MortiseFactory` and `MortiseSetup` are the live ones, unchanged. The verifier is `../onchain/evm`.

The store's address, 0xDa0bf42bf807cb09Ad50ee9f25aa2FB11cbA4d65, is the contract that the first transaction of
0x6C97480FAac0b454534d7350fE83bD91Ae7CcEDc created. The program holds it, so it cannot depend on any code.

## A vault's life

1. The owner makes a policy and a secret. The key is `KECCAK256(secret, policy)`, and each vault holds `KECCAK256(salt, key)`.
2. To spend, the policy's keys sign the operation's hash. The proof shows that the policy in force at the key, under a
   block's state root, approved it. It goes to the verifier, and the operation carries the block's header.
3. To replace the policy, the policy in force approves the update, and anyone sends it to the store. Every vault obeys the
   new one from the next root on. A root is good for 768 seconds, so an operation the old policy approved under a root
   from before the change stays valid until that root is 768 seconds old.
4. The escape hatch keeps a vault spendable without a state proof: the operation names the key, and the account reads the
   store itself. A spend this way ties the vault to its key in public, so a wallet keeps it for when no state proof can
   be had.

An approval can pay, and call any other contract. It cannot install or remove a module, call the vault, Safe7579 or the
key itself, or run code in the vault's place: the draft forbids a proof to change an account's key, code or delegation.

## Privacy in practice

- A wallet gives each vault a salt of its own, so no two vaults on the chain hold the same value.
- A wallet reads the state proof of a key's entry from a node of its own, or asks for many entries at once, so no
  node learns which key is the owner's.
- A wallet sends proofs, operations and updates from addresses with no other link to the owner.
- A new policy governs what the vaults do next; the token allowances the old one gave stay until the owner revokes them.
- `MortisePolicyKey` reads `RootSettle.isVerified`, the history contract and, for the escape hatch, the store's
  entry, so a wallet sends operations to `EntryPoint.handleOps` or to a bundler that accepts those reads.

## Tests

`forge test` runs them on the live chain's own code of Safe, Safe7579, the EntryPoint and the history contract, with real
headers. `e2e.py` runs a vault's whole life on a local chain with real policies, signatures and proofs, each brought to
the verifier deployed from the key's code in transactions of at most 32M gas.
