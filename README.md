<p align="center">
  <a href="https://mortiseagentvault.xyz"><img src="assets/banner.png" alt="Mortise: the post-quantum modular vault for AI agents on Robinhood Chain" width="100%"></a>
</p>

<p align="center">
  <a href="https://mortiseagentvault.xyz"><img src="https://img.shields.io/badge/website-mortiseagentvault.xyz-10142E" alt="Website"></a>
  <a href="https://app.mortiseagentvault.xyz"><img src="https://img.shields.io/badge/app-live-5E5CE6" alt="App"></a>
  <a href="https://docs.mortiseagentvault.xyz"><img src="https://img.shields.io/badge/docs-docs.mortiseagentvault.xyz-10142E" alt="Documentation"></a>
  <a href="https://x.com/mortisevault"><img src="https://img.shields.io/badge/X-@mortisevault-10142E?logo=x&logoColor=white" alt="Mortise on X"></a>
  <a href="https://www.npmjs.com/package/@mortiseagentvault/sdk"><img src="https://img.shields.io/npm/v/@mortiseagentvault/sdk?label=sdk&color=5E5CE6" alt="SDK on npm"></a>
  <a href="https://www.npmjs.com/package/@mortiseagentvault/mcp"><img src="https://img.shields.io/npm/v/@mortiseagentvault/mcp?label=mcp&color=5E5CE6" alt="MCP server on npm"></a>
</p>

<p align="center">
  <a href="https://robinhoodchain.blockscout.com"><img src="https://img.shields.io/badge/Robinhood%20Chain-4663-10142E" alt="Robinhood Chain 4663"></a>
  <a href="#deployed-contracts"><img src="https://img.shields.io/badge/Sourcify-86%20contracts%20verified-5E5CE6" alt="86 contracts verified on Sourcify"></a>
  <a href="#the-post-quantum-lock"><img src="https://img.shields.io/badge/post--quantum-HSS%20%2B%20SLH--DSA-5E5CE6" alt="Post-quantum: HSS (NIST SP 800-208) and SLH-DSA (FIPS 205)"></a>
  <a href="https://eips.ethereum.org/EIPS/eip-7579"><img src="https://img.shields.io/badge/ERC--7579-modular%20account-10142E" alt="ERC-7579"></a>
  <a href="test/MortiseHalmos.t.sol"><img src="https://img.shields.io/badge/Halmos-131%20checks%20passing-5E5CE6" alt="Halmos: 131 checks passing"></a>
  <a href="certora"><img src="https://img.shields.io/badge/Certora-9%20rules%20verified-5E5CE6" alt="Certora: 9 rules verified"></a>
  <a href="foundry.toml"><img src="https://img.shields.io/badge/Solidity-0.8.28-3E4248" alt="Solidity 0.8.28"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-3E4248" alt="MIT license"></a>
</p>

<p align="center">
  <a href="#how-it-works">How it works</a> ·
  <a href="#architecture">Architecture</a> ·
  <a href="#the-post-quantum-lock">Post-quantum lock</a> ·
  <a href="#policy-vaults">Policy vaults</a> ·
  <a href="#bellwether">Bellwether</a> ·
  <a href="#modules">Modules</a> ·
  <a href="#for-agents">For agents</a> ·
  <a href="#for-developers">For developers</a> ·
  <a href="#proven-on-mainnet">Proven on mainnet</a> ·
  <a href="#deployed-contracts">Contracts</a> ·
  <a href="#build-and-test">Build and test</a>
</p>

**Mortise gives an AI agent real spending power on Robinhood Chain and leaves every decision about that power
with the owner.** The owner plugs in what the agent may do, piece by piece: which protocols, which markets, how
much per token and per period, the lowest price it may accept. Any piece comes out again in one owner command,
and the funds never move. A vault can also be born locked: every owner command then carries a wallet signature and a
hash-based post-quantum signature, from HSS, SLH-DSA or both, so breaking ECDSA is no longer enough to sign for it.
A Lock v2 vault can change its scheme later without moving the funds.

- **Modular.** 46 modules are live on mainnet: swaps on Uniswap, PancakeSwap, Aero and 1inch, launch curves, lending, borrowing, fixed
  yield, liquidity, yield vaults, bridges, x402 payments, perps margin, DCA, scheduled tasks, rebalancing,
  auto-compounding, keeper calls to a protocol's own contracts, sub-vaults and the controls that keep the vault
  the owner's. Each one plugs into any vault with the Gate and comes out the same way.
- **Post-quantum.** The lock adds a hash-based signature to every root operation: HSS, which NIST approved in
  SP 800-208, SLH-DSA from FIPS 205, or both at once, and a Lock v2 vault can switch schemes in place. Public contracts,
  `MortiseQuantumCheck` and `MortiseQuantumCheckV2`, answer on chain whether a vault is locked. Agents can sign
  with their own post-quantum key too.
- **Private.** Policy vaults keep their key in one private store, after the draft ERC "Private Policy Keystore".
  Many vaults can follow one policy of hash-based keys without the chain showing which, and every spend rests on
  zero-knowledge proofs that the policy in force approved it.
- **Private AI credit.** A vault prepays USDG once and its agent pays for sessions with AI models out of it. A
  zero-knowledge proof shows that some deposit covers the session, and does not show which, to the server or to anyone
  else. The proof and the server's signatures rest on hash functions alone.
- **Bellwether.** A public measure on chain of how large an elliptic curve discrete logarithm anyone can solve:
  20 fixed challenges from 6 bits up to secp256k1 itself, timed speed tests on fresh points, and a reward pot. Its
  signal, a level from 0 to 3, can pause the vaults that chose to follow it.
- **Built for agents.** An agent acts through the MCP server or the TypeScript SDK with its own key and never
  holds the owner's. One policy engine, the Mortise Gate, checks every action it takes against the owner's
  settings and limits, and anything outside them fails as a whole.
- **Deployed once.** 86 contracts on Robinhood Chain mainnet, every one verified on Sourcify, and the 17 code
  chunks of the policy vaults' verifier, which its constructor checks against its deployment hash. No Mortise
  contract sits behind a proxy or has an upgrade path, and no admin key can reach a vault.

## How it works

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/how-it-works-dark.svg">
    <img src="assets/how-it-works-light.svg" alt="How Mortise works: the owner plugs modules into a vault, here a locked one whose commands need a wallet key and a post-quantum key; a gas tank pays those commands; an AI agent acts through the Mortise Gate, which checks every action against the owner's limits; the vault reaches the protocols, and unplugging a module never moves the funds" width="100%">
  </picture>
</p>

1. The owner creates a vault, with a wallet key alone or born locked with a post-quantum key as well, and plugs
   in what the agent may do: which adapters, which markets, how much per token and period, and the lowest
   acceptable swap rate.
2. The agent, or a strategy module the owner installed, submits actions to the Gate.
3. For each action, an adapter turns it into the exact calls it needs and the tokens that may move.
4. The Gate checks every call against the adapter's declared rules and the owner's settings, runs the batch
   through the vault, then enforces spending limits, swap rates and zero leftover approvals on the real balance
   changes. If anything fails, nothing happens.
5. Unplugging is one owner command. The funds stay in the vault, and the owner can always withdraw directly,
   without the Gate.

**The agent runs the money. The owner sets every limit.**

| An agent can | An agent cannot |
|---|---|
| Swap, lend, borrow, bridge and pay through the adapters the owner allowed | Send funds outside the vault family, or to recipients and routes the owner did not list |
| Spend up to its limit, per token and per period | Use an adapter it was not allowed, or a market the owner did not list or open to it |
| Run due DCA, task and rebalance steps | Sell below a swap rate the owner set |
| Work until the expiry the owner chose | Change its own limits, or act after the owner revokes it |

## Architecture

A Mortise vault is a Safe 1.4.1 account with Safe7579, so each part of it is a standard ERC-7579 module and every
owner command is an ERC-4337 user operation through EntryPoint v0.7. The layers, from the account outwards:

| Layer | Contracts | Standard | Role |
|---|---|---|---|
| Account | Safe 1.4.1 (SafeL2) proxy with Safe7579 v2.0.0 | ERC-4337, ERC-7579 | Holds the funds. Its only Safe owner is a sealed address with no key, so only the root validator can sign for it |
| Creation | `MortiseFactory`, `MortiseSetup`, and a pair for each quantum lock and for policy vaults | Safe setup | Creates each vault at an address fixed by its root and a salt, with Safe7579 and the root installed, and the Gate on every vault but a policy vault, whose key is its only module |
| Root | `MortiseRootValidator`, or `MortiseQuantumLock` or `MortiseQuantumLockV2` on a locked vault | ERC-7579 validator | Validates owner commands: one to ten ECDSA keys or passkeys with a threshold, plus the vault's hash-based signatures on a locked vault (HSS, SLH-DSA or both on Lock v2); guardians and recovery |
| Policy root | `MortisePolicyKey` with `PolicyStore`, `RootCheck` and `RootSettle`, on a policy vault | ERC-7579 validator, draft ERC "Private Policy Keystore" | Runs an operation once a leanVM proof over zero-knowledge proofs shows that the policy in force in the store approved it |
| Messages | `MortiseSigner` | ERC-7579 validator and fallback, ERC-1271, ERC-7739 | Optional message signing by the root, each signature bound to one vault |
| Policy | `MortiseGate` | ERC-7579 executor | The executor every agent and strategy module goes through: checks every call, limit, swap rate and approval |
| Pieces | 34 adapters, 4 strategy modules | Mortise adapter and module interfaces (`IMortise`) | Adapters turn an action into exact calls; strategy modules propose actions on their own. Both plug into the Gate |
| Sub-vaults | `MortiseSubVaults` | ERC-7579 executor | Optional. Creates sub-vaults and lets their parent run them |
| Delay | `MortiseTimelock` | ERC-7579 hook | Optional. Holds every change that widens access for a delay of 1 to 30 days |
| Gas | `MortiseGasTanks`, one `MortiseGasTank` per vault; `MortiseExitTanks`, one `MortiseExitTank` per vault; a second pair for Lock v2 vaults | ERC-4337 paymaster | Optional. Each vault's own tank pays its owner commands within caps; its exit tank pays only the owner's way out, and no one can freeze it |
| Quantum alarm | `BellwetherLadder`, `BellwetherGuard`, `CreatorFeeSplitter` | | Optional for a vault. The ladder measures and signals, the guard pauses the vaults that opted in, the splitter feeds the ladder's pot |
| Holder votes | `MortiseVoterRewards` | | Pays the Mortise Bench voter reward: 10% of each MORTISE creator fee claim, in ETH, to the wallets that voted |
| Around the vault | `MortiseDepositRouter`, `MortiseFeeSplitter`, `MortiseBuybackBurner`, `MortisePauseGuard`, `MortiseX402Escrow`, `MortiseQuantumAgentFactory`, `MortiseCosignedAgentFactory`, `MortiseAgentLeaseFactory`, `MortiseAgentLeaseFactoryV2`, `MortiseRestoreCounter`, `MortiseQuantumCheck`, `MortiseQuantumCheckV2`, `SlhDsaVerifier` | | Deposits with a fee, where the fees go, the circuit breaker, the x402 payer, agents that sign with HSS, agents that need an HSS signature and a co-signer, agent access that ends unless the owner renews it, restores of a post-quantum phrase numbered by a hash chain, the on-chain lock checks, and the SLH-DSA verifier |

## The post-quantum lock

Ethereum wallets sign with ECDSA, and a large enough quantum computer breaks ECDSA. A Mortise vault does not have
to wait for the chain to change: born locked, it needs two signatures on every owner command, the wallet's as
usual and one from a hash-based key built to withstand quantum computers.

| | |
|---|---|
| Signature | HSS (RFC 8554), the stateful hash-based scheme NIST approved in [SP 800-208](https://csrc.nist.gov/pubs/sp/800/208/final): two levels of `LMS_SHA256_M32_H10` with `LMOTS_SHA256_N32_W4` |
| Capacity | 2^20 one-time keys per key, 5,076 bytes per signature, about 650,000 gas to verify on chain |
| Where the key comes from | A new 24-word backup phrase made in the browser or by the SDK. One phrase holds many keys, one per contract and one per rotation |
| One-time keys stay one-time | Every index is recorded before it signs, and the vault accepts an index only above every index it accepted before. A device restored from the phrase is numbered on chain, and older devices stop signing |
| Key changes | The last 1,024 indices only sign a change of key, so a key can always be replaced before it runs out |
| Restores | `MortiseRestoreCounter` numbers each restore of a phrase with the next value of a hash chain the phrase alone produces, so the order of restores depends on no ECDSA key |
| What it covers | Every root operation and every ERC-1271 message of the vault, and through `MortiseQuantumCheck`, its validators, modules and Safe layer |
| Proof on chain | `MortiseQuantumCheck.isLocked(vault)` tells anyone whether a vault needs the hash-based key now and has needed it since it was created |
| Getting there | A vault is born locked from the [app](https://app.mortiseagentvault.xyz) or the SDK, or an existing vault moves under the lock in one operation |
| Guardians | Guardians can replace both keys after a delay of 7 to 90 days that the owner can cancel. A vault is reported locked only when every guardian is itself a locked vault |
| Agents | A quantum agent signs its own calls with HSS, and a relayer it names sends them. The MCP server makes a quantum agent's keys with one command. A co-signed quantum agent needs two keys for everything: its HSS signature, and its co-signer sending the call |

### Lock v2: HSS, SLH-DSA or both

`MortiseQuantumLockV2` keeps every rule above, lets the owner choose the post-quantum scheme, and lets the vault
change it later in place.

| | |
|---|---|
| Schemes | HSS alone, SLH-DSA alone, or both. With both, every owner command needs the wallet key and both post-quantum keys, so a break in one scheme is not enough to sign |
| SLH-DSA | The stateless hash-based scheme of [FIPS 205](https://csrc.nist.gov/pubs/fips/205/final), parameter set SLH-DSA-SHA2-128s (NIST security category 1), 7,856 bytes per signature. It keeps no index, so any device holding the phrase can sign, with no record of past signatures to keep. `SlhDsaVerifier` checks it on chain and passes the NIST ACVP test vectors for this parameter set |
| Changing the scheme | The vault proposes the new keys in a root operation, and each new key signs a proof that its holder has it. Anyone applies the change from 3 days later, within 14 days; until then the current keys keep signing, and the root or any guardian can cancel it until it is applied. When no change is pending, the HSS key can also rotate at once to the phrase's next HSS key |
| Keys used once | No key, HSS or SLH-DSA, is ever installed twice on the same vault |
| Proof on chain | `MortiseQuantumCheckV2.isLocked(vault)` applies every rule of the first check, and also requires every SLH-DSA verifier the vault uses, or would use after a pending change, to have a code hash the check approves. Its first instance also counts a first-lock vault as a guardian of a Lock v2 vault; the second, which the SDK and the app read, counts only Lock v2 vaults |
| Gas | Lock v2 vaults have their own gas tank and exit tank registries, wired to Lock v2 |
| Getting there | A vault is born on Lock v2 from the [app](https://app.mortiseagentvault.xyz), which offers the three schemes, or from the SDK |

The [post-quantum guide](https://docs.mortiseagentvault.xyz/start/post-quantum/) walks through the phrase, the
browser's signing record, restores, key changes and recovery.

## The gas tank

Owner commands are ERC-4337 user operations, and a vault can pay their gas from its own gas tank instead of its
own ETH. Each vault gets its own small paymaster: the owner fills it with ETH and caps what it pays per operation
and per day. It needs no stake and no signing server, no other vault's gas money sits with it, and its ETH can
only go back to the vault or to an address the owner registered. A pauser or a guardian can freeze it, or empty
it into the vault, at any time. The timelock needs paymaster-only mode, and the tank is the vault's own paymaster
for it. More in the
[gas tank guide](https://docs.mortiseagentvault.xyz/start/gas-tank/).

Next to it, a vault can have an exit tank: a second paymaster that pays only the owner's way out. That means
withdrawals to the addresses the owner registered, calls that pause the vault or take access away, sweeping a
sub-vault, cancelling schedules, and the calls that end a pause or a pending recovery once the timelock lets them
run. Only the vault sets its caps and takes ETH out of it, its ETH goes only to the vault, and no pauser, guardian
or stranger can freeze or empty it, so a pause cannot stop it paying the owner's exit.

## Policy vaults

A policy vault keeps its key in one private store, after the draft ERC "Private Policy Keystore"
([ethereum/ERCs#2413](https://github.com/ethereum/ERCs/pull/2413)) and
[Private account abstraction](https://ethresear.ch/t/private-account-abstraction/26517), built for ERC-4337 accounts:
the proof is verified on chain beforehand and the vault reads the result. Any number of vaults can follow one policy,
and one update replaces it for all of them. A vault holds only a salted hash of the policy's key, so the chain does
not show which vaults share a policy.

| | |
|---|---|
| Policy | A program run in leanVM: by default a threshold of leanSPHINCS keys, a hash-based signature scheme, to spend, and another threshold of them to replace the policy. Every proof also opens the policy with the owner's secret, so the secret and the policy's keys together make every spend and every replacement |
| Proof | Each spend rests on one leanVM proof over three zero-knowledge proofs, that the policy in force at the key approved the operation under a state root of Robinhood Chain at most 768 seconds old |
| Verifier | `RootCheck` runs the proof's root checks, which the patched leanVM (`policy-vaults/leanvm.patch`) records from its Rust verifier as EVM code, one segment per transaction, and `RootSettle` settles the query batches over Keccak Merkle paths and marks the statement proven. On mainnet a proof took 14 transactions, each within the chain's 32M gas limit |
| Vault key | `MortisePolicyKey`, an ERC-7579 validator and the vault's only module, runs an operation once its statement is proven, the block's header checked against the history contract. Every approval is an operation the policy proves, so a policy vault signs no off-chain messages, and no approval can change the vault's modules, key, code or delegation |
| Store | `PolicyStore` has no owner: only the policy in force replaces itself. An operation the old policy approved under a root from before the change stays valid until that root is 768 seconds old |
| Escape hatch | Without a state proof, an operation names the key and the vault reads the store directly. Such a spend shows which key the vault follows, so a wallet keeps it for when no state proof can be had |

An operation's validation reads the verifier, the history contract and, for the escape hatch, the store, so it goes
straight to the EntryPoint's `handleOps`, which any address can call, or to a bundler that accepts those reads. The keystore program, the verifier, the contracts and how to
build and test them are in [`policy-vaults/`](policy-vaults).

## Bellwether

ECDSA on Ethereum rests on the elliptic curve discrete logarithm problem over secp256k1, and a large enough
quantum computer solves it. Bellwether measures, in public and on chain, how large an instance of that problem
anyone can solve today, and turns the answer into a signal vaults can act on.

| | |
|---|---|
| Ladder | `BellwetherLadder` holds the 20 challenges of "Brace for impact" ([arXiv 2508.14011](https://arxiv.org/abs/2508.14011)): curves y^2 = x^3 + 7, the form of secp256k1, of 6 to 256 bits, the last one secp256k1 itself. The ladder checks every curve at deployment, and every challenge that falls is recorded for good with its answer |
| Answers | Commit first, reveal in a later block: the commitment binds the answer to its recipient, so an answer copied from a reveal cannot win a rung. For one day after the first correct reveal, the earliest commitment revealed takes the rung |
| Speed tests | Anyone can open a test of 144, 160 or 176 bits. The hash of the L2 block 4 blocks after the opening picks one of 8 curves of that size and a new point on it, so no one can start early. The answer counts only within one day of the opening, and the ladder keeps the fastest time per size |
| Rewards | A rung of 144 bits pays 5% of the pot, 160 bits 10%, 176 bits 15%, 192 bits 20%, 208 bits 30%, 224 and 240 bits the whole pot. The 144- and 160-bit rewards are also capped at $904 and $231,000, priced in ETH through the Chainlink ETH/USD feed. Smaller rungs and secp256k1 itself are recorded only |
| The pot | Anyone can send ETH to the ladder. `CreatorFeeSplitter` splits each MORTISE creator fee claim it receives from Pons: 10% to the pot, 90% to the launch wallet. ETH leaves the ladder only as a reward, to the recipient its solver committed to |
| Signal | `signal()` is a level anyone can read: 1 once a 160-bit rung falls or a 144-bit speed test passes, 2 for 176 bits or a 160-bit test, 3 for 192 bits or a 176-bit test. It never goes down |
| Vault reaction | `BellwetherGuard` is a watcher of `MortisePauseGuard`. A vault joins from its root and picks level 1 or 2; once the signal reaches it, anyone can pause the vault, once per signal level. The pause stops every agent, lease and module, the root still moves the funds and alone lifts the pause, and a locked vault stays locked |
| No owner | None of the three contracts has an owner or an upgrade path. The splitter's launch wallet can hand the recipient role to another address only 30 days after announcing it |

The curves, their orders, the speed-test points and the 3,128 test vectors of the on-chain point check are
reproduced by the Python tools in [`tools/bellwether/`](tools/bellwether).

## Mortise Bench voter rewards

Holders of MORTISE vote on Snapshot, under the space `mortise.eth`, on which addition Mortise builds next.
`MortiseVoterRewards` pays the wallets that vote.

| | |
|---|---|
| The pot | Each daily `run()` claims the MORTISE creator fee through `CreatorFeeSplitter`, records 10% of the claim, the same share the Bellwether pot gets, and moves it into the voter pot from a reserve the launch wallet keeps in the contract; any part the reserve cannot cover waits for the next deposit, and a round is posted only once it is covered. A claim made straight on the splitter is added by the launch wallet with `addShare`, once per claim |
| A round | After a vote closes, the operator posts a Merkle root of each voter's MORTISE at the vote's snapshot block, read from the chain and matched with Snapshot's count, and the round takes the whole pot. The option a wallet picked does not change its share. The launch wallet and the team wallet take no share |
| Payouts | For one day the launch wallet can veto a round, which returns its amount to the pot. Then anyone can pay a voter its share pro rata, in ETH, with its Merkle proof. A voter that refuses ETH, or cannot take it within a 100,000 gas stipend, is owed its share and claims it later |
| Leftovers | A share nobody paid within 30 days after payouts open can be returned to the pot for the next vote |
| No owner | The contract has no owner and no upgrade path. ETH leaves it only to proven voters, to an address a voter names for what it is owed, or, from the reserve alone, back to the launch wallet |

The payout of each vote is built by [`tools/voters/`](tools/voters): `round.mjs` reads the vote from the Snapshot hub
and each voter's balance from the chain, and `merkle.mjs` builds the tree the contract checks.

## Modules

Each module plugs into any vault with the Gate and comes out in one owner command. Adapters carry an agent's actions to a
protocol; strategy modules propose actions on their own, through the same Gate.

| Job | Module | Venues | What it does |
|---|---|---|---|
| Trade | Swaps | Uniswap v2, v3 and v4, PancakeSwap v3 and Infinity, Aero, 1inch | Never below the owner's swap rate |
| | Launch curves | Pons, Flap | Bonding curve buys and sells |
| | Wrap ETH | | Inside the vault only |
| Earn | Lend | Morpho Blue, Kaskad (Aave v3), Lista, Priors | In markets the owner allows |
| | Yield vaults | ERC-4626, Beefy | Deposit and redeem |
| | Fixed yield | Pendle PT | Buy, sell or redeem at maturity |
| | Liquidity | Uniswap v3 and v4, Aero | Inside the owner's price band |
| | Borrow | Morpho Blue, Priors | Under the limits the owner sets |
| Run on its own | DCA | | Buys on a schedule |
| | Scheduled tasks | Chainlink prices | At a time, on an interval or at a price: recurring payments, take-profit and stop-loss |
| | Rebalance | Chainlink prices | Back to target weights |
| | Auto-compound | | Earned fees back into the position |
| Move and pay | Bridges | Across, LayerZero, Chainlink CCIP | On routes the owner lists |
| | x402 payments | Through the Mortise escrow, or a one-time key for sellers that take only a plain key | Pays sellers the owner lists, per call; through a key, within a limit per payment |
| | Perps margin | Lighter | Withdrawals land in the vault |
| | Transfers | | To recipients the owner lists |
| Agents and family | Agent keys | | Expiry, adapters, limits |
| | Sub-vaults | | One per agent or strategy, run by the parent |
| | Family transfers | | Between the owner's vaults only |
| | Agent identity | ERC-8004 | Owned by the vault |
| | Protocol keeper calls | Listed contracts | Only the functions listed when the adapter was created, within their argument and ETH limits |
| Keep it yours | Post-quantum lock | HSS (NIST SP 800-208), SLH-DSA (FIPS 205) | A post-quantum signature on every owner command, in one scheme or both |
| | Gas tank | | Pays owner commands within daily limits |
| | Multisig root | | Up to ten keys and passkeys, M of N |
| | Guardian recovery | | Waits 7 days or more |
| | Timelock | | A delay on changes that widen access |
| | Price breaker | Chainlink prices | Pauses when a price leaves the owner's band |
| | Emergency pause | | Stops every agent and module at once |

Every module, with its market and address, is in the
[module reference](https://docs.mortiseagentvault.xyz/reference/modules/).

## For agents

The MCP server gives an AI agent the vault's tools. An agent sets itself up with one setting, `MORTISE_HOME`: it
makes its own key, asks its owner for a vault with a link the owner signs in the app, finds the vault once it is
made and works inside the owner's limits. The server refuses a root or guardian key as the agent's work key, reads the
agent's limits and simulates every action before it sends it.

```json
{
  "mcpServers": {
    "mortise": {
      "command": "npx",
      "args": ["-y", "@mortiseagentvault/mcp@1.4.0"],
      "env": { "MORTISE_HOME": "/home/you/.mortise" }
    }
  }
}
```

For work where no owner is at hand to sign, an agent can create and run its own vault: it holds the root, a
human's wallet is the guardian, the pause watcher and the one destination for funds, and a timelock makes every
change that widens the agent's room wait longer than the guardian's recovery. See
[Self-run vaults](https://docs.mortiseagentvault.xyz/agents/self-run/).

Either agent can pay for its own language models from the vault. The server's credit tools buy
[private AI credit](mcp/README.md#private-ai-credit) within the vault's cap, ask a model, open a session for another
program, and bring back what is left.

To run the agent with a post-quantum key, make its keys on the machine it runs on:

```bash
npx -y @mortiseagentvault/mcp quantum-new ~/.mortise
```

It writes a new 24-word phrase and a relayer key, both mode 600, and prints the agent's address for the owner to
enable in the Gate. The [agent guide](https://docs.mortiseagentvault.xyz/agents/mcp/) and the
[MCP README](mcp/README.md) cover every tool and setting.

Any agent can also read [Tenny](https://tenny.mortiseagentvault.xyz), the agent of Mortise: the Bellwether signal and
speed tests, its daily reports, the quantum exposure map of Robinhood Chain and live vault checks, as JSON, through
the SDK or the server's Tenny tools, with no key and no vault. See
[Read Tenny](https://docs.mortiseagentvault.xyz/agents/tenny/), and [`agents/tenny`](agents/tenny) for the code
Tenny runs.

## For developers

```bash
npm install @mortiseagentvault/sdk viem
```

| Package | For |
|---|---|
| [`@mortiseagentvault/sdk`](sdk/README.md) | Owners and developers: user operations for the root (one key, several keys or a passkey), vault creation, the Gate, the timelock, sub-vaults, recovery and deposits; vaults born locked with HSS signing from a backup phrase, gas tanks and quantum agents; Lock v2 vaults with HSS, SLH-DSA or both, their key changes and their v2 tanks; agent actions and market ids for every adapter, x402 payments through the escrow, the circuit breaker and the compound module, call adapters for protocol keepers and Pons v3 creator fee vaults, private AI credit, simulation and execution |
| [`@mortiseagentvault/mcp`](mcp/README.md) | AI agents: an MCP server that sets an agent up by itself (its key, a signed vault request, the vault found, or a self-run vault with owner tools under a timelock), reads the agent's limits and the vault, Lock v2 schemes and pending key changes included, simulates actions and sends them through the Gate, asks the owner for more with a signed link, and pays x402 resources from the vault, as an ECDSA agent or as a quantum agent. It also buys private AI credit from the vault and asks models with it |

Both packages are published as bundles with no runtime dependencies. Root user operations go through an
ERC-4337 bundler for EntryPoint v0.7 (Alchemy's serves Robinhood Chain) or straight to the EntryPoint from an
ordinary account. The [SDK quickstart](https://docs.mortiseagentvault.xyz/developers/sdk/) builds a vault and
an agent in a few calls, and [writing a module](https://docs.mortiseagentvault.xyz/developers/modules/) shows
how a new adapter plugs into the Gate.

## Proven on mainnet

Every part below ran on Robinhood Chain mainnet with real funds. User operations went through Alchemy's bundler,
the policy vaults' straight to the EntryPoint from an ordinary account.

| Run | What happened |
|---|---|
| Core | A vault created by its first user operation, an agent set up, ETH wrapped and unwrapped through the Gate from the MCP server, a deposit through the router and a withdrawal; then from the app, vault [`0x33fB…479B`](https://robinhoodchain.blockscout.com/address/0x33fBFd5d7777a348223d4dcC989b0F732D94479B) created, funded and withdrawn |
| Modules | Vault [`0xCC1C…e356`](https://robinhoodchain.blockscout.com/address/0xCC1C3149CfAc4A6b8A9DBd8B7317B6dD3628e356): ETH swapped to cbBTC, cbBTC bridged to Base through Chainlink CCIP, USDG sent to Ethereum through LayerZero and delivered, USDG deposited to Lighter and withdrawn straight back to the vault, and an x402 payment settled through the escrow by a facilitator running the official `@x402/evm` package |
| Post-quantum lock | Vault [`0x63dE…4066`](https://robinhoodchain.blockscout.com/address/0x63dE6BE34BffaE67d1b7CabAE5817Da3F9E74066), born locked, ran a root operation with its wallet signature and its HSS signature ([tx](https://robinhoodchain.blockscout.com/tx/0x838f8286484b4d9239f0716629e09c5496d6d2700e9b98e103737fe19e786305)) |
| Gas tank | The same vault's own tank paid a hybrid-signed root operation within its caps, the vault paying no gas ([tx](https://robinhoodchain.blockscout.com/tx/0x9676c7d5f0d6384f023998d184472bd233e2d9f7159d6ba7b1752fbe3b493df4)) |
| SDK and MCP 0.3.0 | The vault ran a root operation signed by the SDK and paid by its tank ([tx](https://robinhoodchain.blockscout.com/tx/0x776c19a5292ee84cdfad61ac76bb1e9ff8417dc8dcf1f790b9794556dec0ed32)); the MCP server, as a new quantum agent whose calls a relayer sends, wrapped and unwrapped ETH through the Gate ([wrap](https://robinhoodchain.blockscout.com/tx/0x3182225037c0806e1597345befcae9cf57fd677dec0c97fe85de5f7ee3d12f46), [unwrap](https://robinhoodchain.blockscout.com/tx/0xba4e567b8233a05369b0cac3925678371e17acff3babbf0b1ab395835eb08967)) |
| App with the post-quantum key | Vault [`0xf63F…0dBb`](https://robinhoodchain.blockscout.com/address/0xf63F1b66C411878494CA4Bf2BDBf50319d910dBb), created from the app with a wallet key and a post-quantum key, its setup in the same operation: withdrawals paid by its gas tank, the phrase restored on a second device and back in the browser with each restore retiring the other, a key change, and a guardian recovery cancelled from the app |
| Lock v2 | From the SDK 0.5.0 through Alchemy's bundler, vault [`0x60a1…42f4`](https://robinhoodchain.blockscout.com/address/0x60a14d23c2723a5A0a423d4f16b52645e80d42f4) ran root operations paid by its v2 gas tank, and proposed and cancelled a key change. From the app, vault [`0x98bA…4B8c`](https://robinhoodchain.blockscout.com/address/0x98bADE46917c5e71d1Ff01F7566c07aF80D84B8c) was created with a wallet key, HSS and SLH-DSA, its setup in the same operation ([tx](https://robinhoodchain.blockscout.com/tx/0xdb75002c18fc5df38b02858e2c2cb9508c18aceed578e232c381a8113defb603)); a withdrawal signed by all three keys was paid by its gas tank ([tx](https://robinhoodchain.blockscout.com/tx/0x1734a136f4d54403e9d3bb7e8881ab13eba390c3e63ced032715da0ec115e2b2)); a change to HSS alone was proposed ([tx](https://robinhoodchain.blockscout.com/tx/0x3d1ec38e044c7e20bd375bb24df7eb16b1ee94cb520157e72fe52717f244d168)) and cancelled ([tx](https://robinhoodchain.blockscout.com/tx/0x8f0a80a0365b700b404c793036e7df2c2374ec23a81f0e231e65eb0a0420a0d7)) |
| Protocol admin | `MortiseTestProtocol` [`0xCd63…775F`](https://robinhoodchain.blockscout.com/address/0xCd63640Db7B89424D38b1E9dEb265Ef28CF6775F), an Ownable2Step contract verified on Sourcify, handed its owner rights in two steps to the Lock v2 vault [`0x98bA…4B8c`](https://robinhoodchain.blockscout.com/address/0x98bADE46917c5e71d1Ff01F7566c07aF80D84B8c) from the app ([start](https://robinhoodchain.blockscout.com/tx/0x3a2f74c00d03595271fa9b6469ab739c7e2fc59a5d7b08bfbcfbc281a4afbf3e), [accept](https://robinhoodchain.blockscout.com/tx/0x59a77521b30989a80772509441d388f359110dd7f5227c66343e5ffc14457188)). Also from the app, the vault listed one keeper function, `report(uint256)` at most 100000, in a call adapter and gave it to a bot through an agent lease ([tx](https://robinhoodchain.blockscout.com/tx/0x5c7eee9a9f2d39ec4cf7f37a858cc7ab00aa8a30fb7decbca6713fbf1ee57f73)); the bot's first report went through the lease ([tx](https://robinhoodchain.blockscout.com/tx/0xe294b552017349a46820d7fce92d4159c2d27e8c459c57f63b160481867f0d15)), and `MortiseCallAdapterLive.t.sol` checks that state at its block. The lease was then renewed for a day from the app with the next value of its chain, sent from an ordinary wallet ([tx](https://robinhoodchain.blockscout.com/tx/0x553ce893502a029a9b92fbb80f201d142f0314f040178c5e741174c097f363f5)) |
| Policy vaults | Vault [`0x8f4C…D77a`](https://robinhoodchain.blockscout.com/address/0x8f4C51184595a1DFBA6bD3dbeb13B785C0FBD77a), created by its first operation, spent under a policy of one leanSPHINCS key ([tx](https://robinhoodchain.blockscout.com/tx/0x642f92ff4094cd8a7c4475732f0bceeec9c3bf4e28029c1bbe2a6c58d5cff599)); that policy was replaced at its key by a two-of-three policy ([proof](https://robinhoodchain.blockscout.com/tx/0xe90a823f2cc38b26b79cd362f43f013d91a1e8b5a2d88cfea96bf96bafd8270d), [update](https://robinhoodchain.blockscout.com/tx/0xab865417aee0fef7330a618adfbb4e2bcb0b1205d05f044c7c07d766815f42b9)); a second vault, [`0xEBA9…A5E9`](https://robinhoodchain.blockscout.com/address/0xEBA9713F3c019663256388870e97BE23Cf0EA5E9), spent with two of the three keys ([tx](https://robinhoodchain.blockscout.com/tx/0x26a4360e355b52c683f868ca3d4e5b393ef6aea25bd75e9262e7b0873dc387e5)); the old policy's operation was refused once its root had expired, and the first vault spent through the escape hatch ([tx](https://robinhoodchain.blockscout.com/tx/0xdc893539f5a6ddf491148dd30ad4ba29fa8ca83b1dac5477d76e457c35b2b6d4)). Each proof reached the verifier in 14 transactions |
| Private AI credit | Vault [`0x2B66…19e5`](https://robinhoodchain.blockscout.com/address/0x2B66E32e14D20337F3d3a1de7858030a7ec019e5): its agent bought a note of 5 USDG through the Gate ([tx](https://robinhoodchain.blockscout.com/tx/0xb473a9dc21a5be904ee539226d352732563b5f01aa8fd3b14a335c180ed4bddb)), proved to the server that some note covers a session, asked seven models a question with it, and closed the note at what was left ([tx](https://robinhoodchain.blockscout.com/tx/0x801166d5a8418e1fd61a49be73000988ef903f748ddedc3723d2bd1e2439e315)). It then did the same with a second note ([bought](https://robinhoodchain.blockscout.com/tx/0xa27c2d22a7b6b4a6ebe31b7565ef1547a9fc8ce3a2c0f074564bd5c60d25fd6b), [closed](https://robinhoodchain.blockscout.com/tx/0xed7adae12e57fa5cdc486572e28668b80645639b94c4668c8bad79ea343ff2bd)) at `https://credit.mortiseagentvault.xyz`, where the server is open to the agent of any vault |

## What the owner controls

| Setting | What it decides |
|---|---|
| Root | One key or up to ten, ECDSA or passkey, and how many of them must sign. |
| Quantum lock | Optional. Every root operation also needs a hash-based signature (LMS/HSS, NIST SP 800-208; on Lock v2 SLH-DSA, FIPS 205, alone or with HSS), so a key broken by a quantum computer is not enough on its own. On Lock v2 a change of scheme waits 3 days, and the root or a guardian can cancel it until it is applied. Agents choose the same protection one by one through a quantum agent. |
| Guardians | Who can replace a lost root, how many must agree, and how long the change waits (7 to 90 days). The root can cancel it. |
| Agents | Which addresses may act for the vault, and until when. Revoked or expired agents stop at once. |
| Agent leases | Optional, per agent. The vault names a lease as the agent instead of the operator's key, and the operator acts through it only while the owner keeps renewing it with values only the owner can produce. When the renewals stop, the agent stops, with no transaction to revoke it. |
| Adapters | Which protocol connectors each agent or module may use. |
| Markets | Which pools, curves and lending markets each adapter may use: a Uniswap v3 pool, a Uniswap v4 pool by its full key (hook included), a Uniswap v2 pair, a PancakeSwap v3 pool, a PancakeSwap Infinity pool by its full key (hooks included), an Aero pool, a token pair by direction for 1inch, a Pons V2 curve, a Flap pair, a Morpho Blue market, a Morpho Blue market to borrow on with its loan-to-value ceiling, a Lista Lending market, an asset of the Aave v3 pool, Priors lending or borrowing on one agent identity, a Beefy CLM or vault, a Pendle market, the vault's Lighter account, the ERC-8004 identity registry, an ERC-4626 vault, a recipient for each token, an x402 payee, an x402 payee with a limit per payment for one-time keys, an Across route (destination chain, recipient, tokens and lowest rate), a LayerZero route (destination, recipient, lowest rate and highest fee), a CCIP route (destination chain, recipient, token and highest fee), a listed function of a call adapter, and which tokens may move between family vaults. A listed market is open to every agent and module allowed that adapter; each keeps its own limits. |
| Open trading | Optional, per agent and per adapter. Open markets let the agent use any market the adapter accepts, such as any pool of the official Uniswap v3 factory or any Pons V2 curve, without listing each one; an open floor lets it swap pairs the owner never priced in either direction. Limits always apply, and so does every swap rate the owner set. Meant for a sub-vault funded for trading, with each limit sized to its budget. |
| Limits | How much of each token each agent or module may spend per period. |
| Swap rates | The lowest output accepted per unit of input, per token pair, in raw units per 1e36 raw units of input, fine enough for a token worth a trillionth of a cent traded against a 6-decimal stablecoin. For Uniswap v3, Uniswap v4 and Aero liquidity, the two rates of a pair also bound the pool price at which liquidity is added or taken. |
| Strategy modules | Automations that propose actions on their own: tasks on a schedule or a Chainlink price, rebalancing between two tokens, dollar-cost averaging, compounding liquidity fees into their positions. A module learns who triggered it and accepts only the keeper the owner named; its actions pass the same checks as an agent's. |
| Sub-vaults | Separate vaults with no key of their own: the parent vault is their root. The owner creates one at a fixed address, funds it, gives it its own agents and limits, and sweeps it back in one call. One level deep. |
| Family | Linked vaults that can send funds to each other, and nowhere else through the family adapter. |
| Message signing | Optional ERC-1271 signing by the root, each signature bound to one vault through ERC-7739, so it cannot be used on another vault held by the same keys. Agents never sign. Off while a hook such as the timelock is installed. |
| Pause | One switch that freezes every agent and module. The vault or a pauser it names can press it; only the root lifts it. With `MortisePauseGuard` as its pauser, the vault can name several watchers and let anyone pause it once a Chainlink price leaves bounds the owner set. |
| Gas | Optional paymaster-only mode: every root operation must name a paymaster, not the zero address, so the vault's own ETH never pays gas. The vault's own gas tank can be that paymaster: the owner fills it with ETH and caps what it pays per operation and per day. An exit tank, with caps of its own, pays only the owner's way out. |
| Timelock | Optional, and needs paymaster-only mode. Changes that widen what the vault allows, opening trading and anything done to a sub-vault included, wait a delay the owner picks (1 to 30 days); tightening, withdrawals of ETH, tokens and positions (ERC-721) to the owner's registered addresses, and funds and positions brought back from sub-vaults run at once. |

## Guarantees

| ID | Guarantee |
|---|---|
| I1 | Calls reach only targets the adapter declared, in a plain batch, never through delegatecall and never back into the vault. |
| I2 | The included adapters pay every output and position to the vault or its family, or to a recipient or bridge route the owner listed for that adapter, and grant no operator rights, apart from `X402PayerAdapter` and `MortiseCallAdapter` below. Lighter deposits credit the vault's own Lighter account. x402 payments wait in the x402 escrow for their listed payee, and after the deadline anyone can send an uncollected payment back to the vault. For sellers that take only a plain key, `X402PayerAdapter` sends exactly what a listed payee's signed authorization pays, up to the owner's limit per payment, to a one-time key the agent holds; since the agent holds that key, what it moves through this adapter is bounded by its USDG limit, not by the listed payees. Open trading never adds a recipient, a route, an ERC-4626 vault, a Lista Lending market, a Morpho borrowing ceiling, an x402 payee or payee limit, a Priors identity to borrow on, a Beefy target or a Pendle market. `MortiseCallAdapter` makes only the calls listed when it was created, within their argument and ETH limits, and every token it watches counts against the agent's limits; open trading turns none of them on. |
| I3 | No approval the batch leaves behind can move funds: every ERC-20 approve in it must end at zero, and so must every approve on Uniswap's Permit2. A Permit2 run by another protocol, such as PancakeSwap's, can pull nothing afterwards, because the ERC-20 allowance to it is back at zero. |
| I4 | Without the optional signer, or while a hook such as the timelock is installed, the vault signs no ERC-1271 message, so no off-chain permit can move its funds. Otherwise only the root signs, and each signature is bound to that one vault. |
| I5 | Limits count raw balance changes, so fee-on-transfer and stock tokens are charged exactly. |
| I6 | Agents and modules cannot change settings, install modules or rotate the root; a pauser can only pause. Guardians replace the root only after their delay, which the root can cancel. |
| I7 | The root can always move the vault's assets directly, without the Gate, whatever the Gate, the adapters or the agents do. With the timelock, to its registered addresses at once and elsewhere after the delay. |
| I8 | Open trading never lifts a limit or a swap rate the owner set: a token with no limit cannot be spent, and an open floor applies only to pairs with no rate in either direction, ETH and WETH counted as one. |
| I9 | Only its parent runs a sub-vault, never the parent's agents, and the parent can never lose that control: a sub-vault never calls itself, Safe7579 or the module that holds it, so its modules never change. |
| I10 | On a vault that `MortiseQuantumCheck.isLocked` reports locked, no root operation runs and no ERC-1271 message is valid without the hash-based key, and no module or Safe entry outside the lock's set can act for it: an operation needs a valid HSS signature over it as well as the root's keys, a message only answers if such an operation approved its digest, and each one-time key signs once, never again on the same vault. The one other way to replace the root is guardian recovery, by guardians that are locked vaults with a root of their own, never sub-vaults, after the delay; while any guardian approval stands, the vault is not reported locked. |
| I11 | On a vault that `MortiseQuantumCheckV2.isLocked` reports locked (its second instance, which the SDK and the app read), I10 holds for every post-quantum key the vault holds: an operation needs a valid signature from each of them, its HSS key signs each index once, and its SLH-DSA key is checked by a verifier whose code the check approves. A change of scheme the vault proposes takes effect no sooner than 3 days later, within 14 days, and only for keys whose holders signed for it; guardian recovery replaces keys only after its own delay, as in I10. No key is ever installed twice on the same vault. |

## Deployed contracts

Robinhood Chain mainnet, chain id 4663. Every Mortise contract is deployed once and never upgraded, and the source
of each one, Safe7579 included, is verified on [Sourcify](https://sourcify.dev). The full record is
[`deployments/4663.json`](deployments/4663.json).

| Contract | Role | Address |
|---|---|---|
| MortiseFactory | Creates vaults at an address fixed by the root and a salt | [`0xCbB00808600C62C008C9F6cd3b8A0b0a1374d3A8`](https://robinhoodchain.blockscout.com/address/0xCbB00808600C62C008C9F6cd3b8A0b0a1374d3A8) |
| MortiseSetup | Installs Safe7579, the root validator and the Gate as a vault is created | [`0x0085085ce5771B03Fb0E9f4DbA802189cb9F9Dc5`](https://robinhoodchain.blockscout.com/address/0x0085085ce5771B03Fb0E9f4DbA802189cb9F9Dc5) |
| MortiseRootValidator | The root: one to ten keys or passkeys, guardians and recovery | [`0xD10b7D017C00f078F4b39c348Ba50Af9422FC6cC`](https://robinhoodchain.blockscout.com/address/0xD10b7D017C00f078F4b39c348Ba50Af9422FC6cC) |
| MortiseGate | The policy engine every agent and module action passes | [`0x5713DF62cFa2dACe935fc207543817dd6348b567`](https://robinhoodchain.blockscout.com/address/0x5713DF62cFa2dACe935fc207543817dd6348b567) |
| MortiseTimelock | A delay on every change that widens what the vault allows | [`0x45d02022232D78AA78716B837DDD63fb57Af40Be`](https://robinhoodchain.blockscout.com/address/0x45d02022232D78AA78716B837DDD63fb57Af40Be) |
| MortiseSubVaults | Creates sub-vaults and lets their parent run them | [`0x7d42FD334B2e342234eb47c0Caf4b3012260F81b`](https://robinhoodchain.blockscout.com/address/0x7d42FD334B2e342234eb47c0Caf4b3012260F81b) |
| MortiseSigner | ERC-1271 signing by the root, bound to one vault through ERC-7739 | [`0x4b26cb1c6f31d1749F741cC7dF5e25B4CbfF827a`](https://robinhoodchain.blockscout.com/address/0x4b26cb1c6f31d1749F741cC7dF5e25B4CbfF827a) |
| MortiseDepositRouter | Deposits of ETH or any ERC-20, 0.1% fee, never above 0.5% | [`0x34f6Da2b9EE2e97d77b0320B05A1584804f4D89d`](https://robinhoodchain.blockscout.com/address/0x34f6Da2b9EE2e97d77b0320B05A1584804f4D89d) |
| UniswapV3Adapter | Swaps on Uniswap v3 | [`0x61DCf90FeE816EbD025766663cDF0598AE916f79`](https://robinhoodchain.blockscout.com/address/0x61DCf90FeE816EbD025766663cDF0598AE916f79) |
| UniswapV3LiquidityAdapter | Uniswap v3 liquidity inside the price band | [`0x6581543E5b0b42E3dD066e1eF6AF4C6a60309aF2`](https://robinhoodchain.blockscout.com/address/0x6581543E5b0b42E3dD066e1eF6AF4C6a60309aF2) |
| UniswapV4Adapter | Swaps on Uniswap v4, hooked pools included | [`0x0A2C90C1CF8a827515971d9913E988f716DF73f6`](https://robinhoodchain.blockscout.com/address/0x0A2C90C1CF8a827515971d9913E988f716DF73f6) |
| UniswapV4LiquidityAdapter | Uniswap v4 liquidity inside the price band | [`0x0Af90790a50295D396408a71F9cCC7b49bF4ec19`](https://robinhoodchain.blockscout.com/address/0x0Af90790a50295D396408a71F9cCC7b49bF4ec19) |
| PonsV2Adapter | Buys and sells on Pons V2 bonding curves | [`0x16Cb81C4C61FA7064D7325B8fA344E45833A391D`](https://robinhoodchain.blockscout.com/address/0x16Cb81C4C61FA7064D7325B8fA344E45833A391D) |
| PonsV2Trader | Routes each Pons V2 trade to its token's curve | [`0x86775d6Ce307aAc55a42eB86612FC2b3aB55677a`](https://robinhoodchain.blockscout.com/address/0x86775d6Ce307aAc55a42eB86612FC2b3aB55677a) |
| FlapAdapter | Buys and sells through the Flap Portal | [`0x869bb75F26D03a4B23952f1A29960bE015eE2bDa`](https://robinhoodchain.blockscout.com/address/0x869bb75F26D03a4B23952f1A29960bE015eE2bDa) |
| MorphoBlueAdapter | Supply and withdraw on Morpho Blue | [`0xA972dF5d1196f5a0247de2d81fDAf801796C1D16`](https://robinhoodchain.blockscout.com/address/0xA972dF5d1196f5a0247de2d81fDAf801796C1D16) |
| Erc4626Adapter | Deposits into ERC-4626 vaults | [`0xD4d2827b2a8580bd6DbF2F0Bdcce239F795aAa61`](https://robinhoodchain.blockscout.com/address/0xD4d2827b2a8580bd6DbF2F0Bdcce239F795aAa61) |
| TransferAdapter | Transfers to listed recipients | [`0x9171159781C91133009EEfEb528397b256aEf347`](https://robinhoodchain.blockscout.com/address/0x9171159781C91133009EEfEb528397b256aEf347) |
| WethAdapter | Wraps and unwraps ETH | [`0xcb7EE95d267676Cc875a64A293A353604d497F30`](https://robinhoodchain.blockscout.com/address/0xcb7EE95d267676Cc875a64A293A353604d497F30) |
| AcrossAdapter | Bridges through Across on listed routes | [`0x3716d6CD2D06CEC9a1e9067eaEdD2D2F7467bD21`](https://robinhoodchain.blockscout.com/address/0x3716d6CD2D06CEC9a1e9067eaEdD2D2F7467bD21) |
| FamilyTransferAdapter | Transfers between linked vaults | [`0x398f4003F11197d70744D14423114D81280B5042`](https://robinhoodchain.blockscout.com/address/0x398f4003F11197d70744D14423114D81280B5042) |
| DcaModule | The same swap on a schedule | [`0xC319309684725a0cF3F712F630A9e7c63ACE345a`](https://robinhoodchain.blockscout.com/address/0xC319309684725a0cF3F712F630A9e7c63ACE345a) |
| AutomationModule | Scheduled, recurring and price-triggered tasks | [`0x2aFf436334EbcafA4233363fcAf95bFE63219d7d`](https://robinhoodchain.blockscout.com/address/0x2aFf436334EbcafA4233363fcAf95bFE63219d7d) |
| RebalanceModule | Keeps two tokens at target weights | [`0xe6e501a2A6422587E8c81813B805D52B4b4fFc57`](https://robinhoodchain.blockscout.com/address/0xe6e501a2A6422587E8c81813B805D52B4b4fFc57) |
| UniswapV2Adapter | Swaps on Uniswap v2 | [`0x41D0Be363De3b05F4A3C94820B690b1851A8a1Ed`](https://robinhoodchain.blockscout.com/address/0x41D0Be363De3b05F4A3C94820B690b1851A8a1Ed) |
| PancakeV3Adapter | Swaps on PancakeSwap v3 | [`0xe35C76466C723C88E75B12469E813488065b6Eab`](https://robinhoodchain.blockscout.com/address/0xe35C76466C723C88E75B12469E813488065b6Eab) |
| PancakeInfinityAdapter | Swaps on PancakeSwap Infinity | [`0x1e403cf84375845216EB8335C84724033FB4FE44`](https://robinhoodchain.blockscout.com/address/0x1e403cf84375845216EB8335C84724033FB4FE44) |
| AeroSlipstreamAdapter | Swaps on Aero | [`0x8Ef073497C2782b31Bd691A8230FDcc6E9c1Aa0C`](https://robinhoodchain.blockscout.com/address/0x8Ef073497C2782b31Bd691A8230FDcc6E9c1Aa0C) |
| OneInchAdapter | Swaps through 1inch | [`0xBBf54683bEa7964D4F54F68e61F50053e4a348FF`](https://robinhoodchain.blockscout.com/address/0xBBf54683bEa7964D4F54F68e61F50053e4a348FF) |
| SushiAdapter | Swaps through Sushi | [`0xF03FDF71b37473865B7aee99ff1349458efE6bD1`](https://robinhoodchain.blockscout.com/address/0xF03FDF71b37473865B7aee99ff1349458efE6bD1) |
| ListaLendingAdapter | Supply and withdraw on Lista Lending | [`0x91880854d8738564FcC681E2A14CD9186e7a0508`](https://robinhoodchain.blockscout.com/address/0x91880854d8738564FcC681E2A14CD9186e7a0508) |
| AaveV3Adapter | Supply and withdraw on Kaskad (Aave v3) | [`0x3b1e415443ccBB11c5B0e64a71A33c6F3Ab70989`](https://robinhoodchain.blockscout.com/address/0x3b1e415443ccBB11c5B0e64a71A33c6F3Ab70989) |
| PriorsAdapter | Lending to and borrowing from Priors | [`0xc7FB4a6B54b3ba55E31A7F58bA5d45169B2A6Fe9`](https://robinhoodchain.blockscout.com/address/0xc7FB4a6B54b3ba55E31A7F58bA5d45169B2A6Fe9) |
| BeefyAdapter | Beefy CLMs and vaults | [`0x61dB2eFA7561A9b99E3226d118b5Db9b7F63b92a`](https://robinhoodchain.blockscout.com/address/0x61dB2eFA7561A9b99E3226d118b5Db9b7F63b92a) |
| PendleAdapter | Fixed yield with Pendle PT | [`0xe7B2BbFc3b2d5eE81991043A1FE35B52D86Fa249`](https://robinhoodchain.blockscout.com/address/0xe7B2BbFc3b2d5eE81991043A1FE35B52D86Fa249) |
| AeroLiquidityAdapter | Aero liquidity inside the price band | [`0x61DF34fE62a3276D819EA9D599479615b63a1DB0`](https://robinhoodchain.blockscout.com/address/0x61DF34fE62a3276D819EA9D599479615b63a1DB0) |
| LighterAdapter | USDG margin in the vault's own Lighter account | [`0xEE4CBD35bA70cd69d71D3b130f142b1886f7F67a`](https://robinhoodchain.blockscout.com/address/0xEE4CBD35bA70cd69d71D3b130f142b1886f7F67a) |
| LayerZeroOftAdapter | USDG through LayerZero on listed routes | [`0x61FE2335508cB2Cf818b173d6900bAE8cC720eAf`](https://robinhoodchain.blockscout.com/address/0x61FE2335508cB2Cf818b173d6900bAE8cC720eAf) |
| CcipAdapter | Tokens through Chainlink CCIP on listed routes | [`0xfA875b19C28d32eeebfc5cE2d33dF1Df634f06e9`](https://robinhoodchain.blockscout.com/address/0xfA875b19C28d32eeebfc5cE2d33dF1Df634f06e9) |
| MorphoBorrowAdapter | Borrowing on Morpho Blue under the owner's ceiling | [`0xA89b35F26466d28D4270B728DA6B6643888707f0`](https://robinhoodchain.blockscout.com/address/0xA89b35F26466d28D4270B728DA6B6643888707f0) |
| Erc8004Adapter | An ERC-8004 agent identity owned by the vault | [`0x40714A05fF27C0fF24106299b1b584BCaedAa76b`](https://robinhoodchain.blockscout.com/address/0x40714A05fF27C0fF24106299b1b584BCaedAa76b) |
| MortiseX402Escrow | Stands as the payer of x402 payments through ERC-1271 | [`0x0fCB7f2e7023e94eCD7c31D831b3f172931723e1`](https://robinhoodchain.blockscout.com/address/0x0fCB7f2e7023e94eCD7c31D831b3f172931723e1) |
| X402Adapter | Funds x402 payments to listed payees | [`0xa3e7A52413be4c050f9d613c00b614f5dc59cCEb`](https://robinhoodchain.blockscout.com/address/0xa3e7A52413be4c050f9d613c00b614f5dc59cCEb) |
| X402PayerAdapter | Funds a one-time key for an x402 payment to a listed payee, within its limit per payment | [`0x5560b2792462523aa8574E896437Da5EbEd20A1C`](https://robinhoodchain.blockscout.com/address/0x5560b2792462523aa8574E896437Da5EbEd20A1C) |
| MortiseCallAdapterFactory | Creates call adapters, each at an address that follows from its configuration | [`0x10cB6863B1D882076eA14D936500e9308074F5f5`](https://robinhoodchain.blockscout.com/address/0x10cB6863B1D882076eA14D936500e9308074F5f5) |
| MortisePauseGuard | Watchers and Chainlink price bounds that pause the vault | [`0x0a880ce9c5D521AC35Dd7215238a84EB715e8eb0`](https://robinhoodchain.blockscout.com/address/0x0a880ce9c5D521AC35Dd7215238a84EB715e8eb0) |
| CompoundModule | Puts liquidity fees back into their positions | [`0xfd774AdE825d243B08b4e028B59216E39A0Cd4a0`](https://robinhoodchain.blockscout.com/address/0xfd774AdE825d243B08b4e028B59216E39A0Cd4a0) |
| MortiseQuantumLock | The root of a locked vault: its keys and an HSS signature on every root operation | [`0x5fB0b325d51849ddDA549f4FE893581a30ce1664`](https://robinhoodchain.blockscout.com/address/0x5fB0b325d51849ddDA549f4FE893581a30ce1664) |
| MortiseSetup (quantum lock) | Sets up vaults born locked | [`0xfB0135aD755F8b718317a05A31Efc127D07e45F5`](https://robinhoodchain.blockscout.com/address/0xfB0135aD755F8b718317a05A31Efc127D07e45F5) |
| MortiseFactory (quantum lock) | Creates vaults born locked | [`0xCca31967ae0cDe16543B7C7312EeD2BB5F56415A`](https://robinhoodchain.blockscout.com/address/0xCca31967ae0cDe16543B7C7312EeD2BB5F56415A) |
| MortiseSigner (quantum lock) | ERC-1271 for locked vaults, for digests approved on chain | [`0x1ED337bf95b8DFCb6a9aFcC96a576e48A04cb592`](https://robinhoodchain.blockscout.com/address/0x1ED337bf95b8DFCb6a9aFcC96a576e48A04cb592) |
| MortiseTimelock (quantum lock) | The timelock of locked vaults | [`0x033cb237C9884E61f8629Ec1CB20a53A4Bf51993`](https://robinhoodchain.blockscout.com/address/0x033cb237C9884E61f8629Ec1CB20a53A4Bf51993) |
| MortiseQuantumCheck | Answers on chain whether a vault is locked | [`0x92d006B925556335FfF36A5169B254E8E8692941`](https://robinhoodchain.blockscout.com/address/0x92d006B925556335FfF36A5169B254E8E8692941) |
| MortiseQuantumAgentFactory | Creates quantum agents that sign with HSS | [`0x063fA59C6B6938d6e2Acf07BAED9c5D644A05131`](https://robinhoodchain.blockscout.com/address/0x063fA59C6B6938d6e2Acf07BAED9c5D644A05131) |
| MortiseGasTanks | One gas tank paymaster per vault | [`0xDE7e58b3a3e28Cb52b89430a568E4f374DBF273A`](https://robinhoodchain.blockscout.com/address/0xDE7e58b3a3e28Cb52b89430a568E4f374DBF273A) |
| MortiseBuybackBurner | Buys MORTISE in its Pons pool and burns it | [`0xC952490A4B76575a3450F5462C21dd4bfdbe72EF`](https://robinhoodchain.blockscout.com/address/0xC952490A4B76575a3450F5462C21dd4bfdbe72EF) |
| MortiseFeeSplitter | Receives the deposit fees and sends 70% of their ETH to the buyback burner, 30% to the research vault | [`0xFbEF697601ad89DaA81cd228dF7d0fdAf8fb34c1`](https://robinhoodchain.blockscout.com/address/0xFbEF697601ad89DaA81cd228dF7d0fdAf8fb34c1) |
| MortiseAgentLeaseFactory | Creates agent leases that end unless the owner renews them | [`0x6780e116749Ee4DEafd3B312D69E2aC794a74A98`](https://robinhoodchain.blockscout.com/address/0x6780e116749Ee4DEafd3B312D69E2aC794a74A98) |
| MortiseExitTanks | One exit tank paymaster per vault, paying only the owner's way out | [`0x10ae98D27Daa0aF46BE1890C59E6f36b36f41041`](https://robinhoodchain.blockscout.com/address/0x10ae98D27Daa0aF46BE1890C59E6f36b36f41041) |
| MortiseCosignedAgentFactory | Creates quantum agents that need an HSS signature and a co-signer | [`0x79916c6D06d16f2d23F1cfE8EF5b6FCb03Aad09A`](https://robinhoodchain.blockscout.com/address/0x79916c6D06d16f2d23F1cfE8EF5b6FCb03Aad09A) |
| MortiseRestoreCounter | Numbers the restores of a post-quantum phrase down a hash chain | [`0xc8C5Eab02c85E532e976dee7908449c224809Ed3`](https://robinhoodchain.blockscout.com/address/0xc8C5Eab02c85E532e976dee7908449c224809Ed3) |
| SlhDsaVerifier | Verifies SLH-DSA-SHA2-128s signatures (FIPS 205) | [`0x69f2f5a002ACF42e49c2e3A785576ba1c4A6A4b3`](https://robinhoodchain.blockscout.com/address/0x69f2f5a002ACF42e49c2e3A785576ba1c4A6A4b3) |
| MortiseQuantumLockV2 | The root of a Lock v2 vault: its keys and HSS, SLH-DSA or both on every root operation | [`0xbE0D875017Ad76f334A1d560dE1497F07D3aB797`](https://robinhoodchain.blockscout.com/address/0xbE0D875017Ad76f334A1d560dE1497F07D3aB797) |
| MortiseSetup (Lock v2) | Sets up vaults born on Lock v2 | [`0x3Cfb6947059780f6775025de6AaF24C871795661`](https://robinhoodchain.blockscout.com/address/0x3Cfb6947059780f6775025de6AaF24C871795661) |
| MortiseFactory (Lock v2) | Creates vaults born on Lock v2 | [`0x03bb03E3bdA48f9442370D5C53a3239632Dae862`](https://robinhoodchain.blockscout.com/address/0x03bb03E3bdA48f9442370D5C53a3239632Dae862) |
| MortiseSigner (Lock v2) | ERC-1271 for Lock v2 vaults, for digests approved on chain | [`0x649c2D38ED72c5e60aB70252b46f8466DE254E23`](https://robinhoodchain.blockscout.com/address/0x649c2D38ED72c5e60aB70252b46f8466DE254E23) |
| MortiseTimelock (Lock v2) | The timelock of Lock v2 vaults | [`0x79082D2ACe03204cb6C5A25e7EBBec116AD2e324`](https://robinhoodchain.blockscout.com/address/0x79082D2ACe03204cb6C5A25e7EBBec116AD2e324) |
| MortiseQuantumCheckV2 | Answers on chain whether a Lock v2 vault is locked, also counting first-lock vaults as guardians | [`0x6bB2d82480dE43d9F84BD4a90a9bd7343e6f1Ae0`](https://robinhoodchain.blockscout.com/address/0x6bB2d82480dE43d9F84BD4a90a9bd7343e6f1Ae0) |
| MortiseGasTanks (Lock v2) | One gas tank paymaster per Lock v2 vault | [`0xbdEDb9e0E4c5ba27aD6C6813d0c88F8F11A5d990`](https://robinhoodchain.blockscout.com/address/0xbdEDb9e0E4c5ba27aD6C6813d0c88F8F11A5d990) |
| MortiseExitTanks (Lock v2) | One exit tank paymaster per Lock v2 vault, paying only the owner's way out | [`0xbb0bDBF6Db97Bb0fC123FFb6687854D5C63D0748`](https://robinhoodchain.blockscout.com/address/0xbb0bDBF6Db97Bb0fC123FFb6687854D5C63D0748) |
| BellwetherLadder | The 20 ECDLP challenges, the speed tests, the reward pot and the signal | [`0x3cb48f8712f0b2D3f764D3938Cf0B799207b1574`](https://robinhoodchain.blockscout.com/address/0x3cb48f8712f0b2D3f764D3938Cf0B799207b1574) |
| CreatorFeeSplitter | Splits each MORTISE creator fee claim: 10% to the Bellwether pot, 90% to the launch wallet | [`0x51d018309F52f19a026E53B02e69E3f031Eb1635`](https://robinhoodchain.blockscout.com/address/0x51d018309F52f19a026E53B02e69E3f031Eb1635) |
| BellwetherGuard | Pauses the vaults that opted in once the signal reaches their level | [`0x62DE43077C5Fb42a373Fe1a46d725012a914E29A`](https://robinhoodchain.blockscout.com/address/0x62DE43077C5Fb42a373Fe1a46d725012a914E29A) |
| OneInchAdapterV2 | Swaps through 1inch's `swap`, paid from the router's own balance | [`0x5acEF57eE53aeb5Ba8C74CfdC2897Fe5d8dF2096`](https://robinhoodchain.blockscout.com/address/0x5acEF57eE53aeb5Ba8C74CfdC2897Fe5d8dF2096) |
| MortiseAgentLeaseFactoryV2 | Creates agent leases whose module triggers also need the Gate to name them | [`0xbA4441168557a3feA0897b897A00A8F0333791C8`](https://robinhoodchain.blockscout.com/address/0xbA4441168557a3feA0897b897A00A8F0333791C8) |
| MortiseCallAdapterFactoryV2 | Creates call adapters that refuse the Gate, its adapters and the other Mortise contracts on its list as targets | [`0xaeBed45522ed82333Def55E4eB530948039391F5`](https://robinhoodchain.blockscout.com/address/0xaeBed45522ed82333Def55E4eB530948039391F5) |
| MortiseQuantumCheckV2 (second instance) | Answers on chain whether a Lock v2 vault is locked, counting only Lock v2 guardians; the SDK and the app read it | [`0x7E10Eb55c35FA565A0aDE2F0D88592358e9E9ecc`](https://robinhoodchain.blockscout.com/address/0x7E10Eb55c35FA565A0aDE2F0D88592358e9E9ecc) |
| MortiseVoterRewards | Pays the Mortise Bench voter reward from 10% of each MORTISE creator fee claim | [`0xcd708C3B47E20Bc494a02f85d9Eb41976d6C4aeb`](https://robinhoodchain.blockscout.com/address/0xcd708C3B47E20Bc494a02f85d9Eb41976d6C4aeb) |
| RootCheck | Runs the root checks of a keystore proof, segment by segment | [`0xC70A3D2614eb3815A24DD1A12E048CD0267468c1`](https://robinhoodchain.blockscout.com/address/0xC70A3D2614eb3815A24DD1A12E048CD0267468c1) |
| RootSettle | Settles a keystore proof's query batches and marks its statement proven | [`0x802b205AA6111384CBf7C543AcE03490107a4927`](https://robinhoodchain.blockscout.com/address/0x802b205AA6111384CBf7C543AcE03490107a4927) |
| PolicyStore | The policy in force at each key of the policy vaults | [`0xDa0bf42bf807cb09Ad50ee9f25aa2FB11cbA4d65`](https://robinhoodchain.blockscout.com/address/0xDa0bf42bf807cb09Ad50ee9f25aa2FB11cbA4d65) |
| MortisePolicyKey | The key of every policy vault | [`0x46E3249bF0939Ce587C4c339f63448f5aA9298bb`](https://robinhoodchain.blockscout.com/address/0x46E3249bF0939Ce587C4c339f63448f5aA9298bb) |
| MortisePolicySetup | Sets up policy vaults with that key and no other module | [`0x4782fF1d0Ee5cBB5081B8e863C8ea9952F449f98`](https://robinhoodchain.blockscout.com/address/0x4782fF1d0Ee5cBB5081B8e863C8ea9952F449f98) |
| MortiseFactory (policy vaults) | Creates policy vaults | [`0x58Cc78ea3baB5fDDEeb67d82bC831B899B858Dca`](https://robinhoodchain.blockscout.com/address/0x58Cc78ea3baB5fDDEeb67d82bC831B899B858Dca) |
| MortiseCreditPool | Holds the deposits of private AI credit and pays what is left of a closed note to its vault | [`0xBf9D8893432b55744c4B5bd6447C76D421b7B8e7`](https://robinhoodchain.blockscout.com/address/0xBf9D8893432b55744c4B5bd6447C76D421b7B8e7) |
| CreditAdapter | Buys and closes notes of that pool for a vault | [`0xCb8Edf7506D51c80A49F55738EeE19c44f37c245`](https://robinhoodchain.blockscout.com/address/0xCb8Edf7506D51c80A49F55738EeE19c44f37c245) |

`script/MortiseDeploy.s.sol` deploys Safe7579 v2.0.0 first, then every contract the record lists under `contracts`, through the Safe singleton
factory (`0x914d7Fec6aaC8cd542e72Bca78B30650d45643d7`). Each address depends only on the code, its constructor
arguments and the salt, so it is the same whoever sends the transactions. The contracts are built without a
metadata hash, so comments and file paths never change an address and a rebuild of this repository gives the same
bytecode; Sourcify matches every byte of each contract's creation and runtime code. The contracts went live from
commit `5fbb21f` in blocks 127492191 to 127492427, the 21 added since from commit `344a51c` in blocks 128638726 to
128638841, the quantum lock from commit `538df70` in blocks 129077011 to 129077031, the gas tanks from commit
`8136f96` in block 129417642, the fee splitter and buyback burner from commit `434fff4` in blocks 130100218 to
130100227, the agent lease factory, exit tanks, co-signed agent factory and restore counter from commit `ac25482` in
blocks 131087713 to 131087750, Lock v2 with its SLH-DSA verifier, check and tanks from commit `56fb1fa` in blocks
132182618 to 132182658, Bellwether's ladder, creator fee splitter and guard from commit `b76cbfd` in blocks
132903213 to 132903221, the x402 payer from commit `4fb286e` in block 133440185, the call adapter factory from
commit `ce9700e` in block 134520342, the second 1inch adapter, agent lease factory and call adapter factory from
commit `e010b17` in blocks 135363448 to 135363505, and the second instance of Lock v2's check from commit `842d700`
in block 135640344, all by the same script; `MortiseVoterRewards` went live from commit `3b1e63f` in block
139584343, deployed directly by the deployer. The policy vault contracts went live in blocks 145589875 to 145589993,
after the 17 code chunks `RootCheck` runs, deployed directly by the deployer except `PolicyStore`, which the first
transaction of `0x6C97480FAac0b454534d7350fE83bD91Ae7CcEDc` created; their sources are in
[`policy-vaults/`](policy-vaults), and the record lists them under `policyVaults`. The credit pool and its adapter
went live from commit `9b5a0d8` in blocks 148319439 to 148319461, deployed by `script/CreditDeploy.s.sol`; what notes
spend goes to the admin vault, and the record lists them under `privateCredit`. The deposit router's
fees go to the fee splitter `0xFbEF697601ad89DaA81cd228dF7d0fdAf8fb34c1`. The router was deployed to
`0x7441f34bE1d3aCD537c62f8F1a524FF258147E32`, and the fee splitter and buyback burner to
`0x3479aD05eA7f405859F0835ACba7016DeEEbBb64`; all three were handed over, in two steps, to a first admin vault
born locked, and on 9 December 2026, again in two steps, to the admin vault
`0xf2c7a012FC08f1643B238D3B26FbE3EA7F5dA50C`, born on Lock v2 with both HSS and SLH-DSA, so every owner command
needs its wallet key and both post-quantum keys. The router was deployed with the fee recipient
`0x3c631944b878276B21971bDc6533511138dC3070`, which is part of its address, so the script still takes that value.
Run again with the router owner and fee recipient the router was deployed with, the script deploys nothing; with any
other values it stops before sending anything:

```bash
MORTISE_ROUTER_OWNER=<owner> MORTISE_FEE_RECIPIENT=<recipient> \
  forge script script/MortiseDeploy.s.sol --rpc-url <rpc-url> --broadcast
```

### Contracts Mortise builds on

All on Robinhood Chain mainnet. Safe7579 v2.0.0 is deployed by the Mortise deployment script from its official
release artifact, at its canonical address.

| Contract | Address |
|---|---|
| Safe 1.4.1 SafeL2 singleton | `0x29fcB43b46531BcA003ddC8FCB67FFE91900C762` |
| SafeProxyFactory 1.4.1 | `0x4e1DCf7AD4e460CfD30791CCC4F9c8a4f820ec67` |
| Safe7579 v2.0.0 | `0x7579d6Dd6F1e9F57729a59049174ed6Fd7fC0003` |
| EntryPoint v0.7 | `0x0000000071727De22E5E9d8BAf0edAc6f37da032` |
| Permit2 | `0x000000000022D473030F116dDEE9F6B43aC78BA3` |
| Uniswap Universal Router 2.1.2 | `0x204FAca1764B154221e35c0d20aBb3c525710498` |
| Morpho Blue | `0x9D53d5E3bd5E8d4Cbfa6DB1ca238AEA02E651010` |
| Across SpokePool | `0xD29C85F15DF544bA632C9E25829fd29d767d7978` |
| Uniswap v3 factory | `0x1f7d7550B1b028f7571E69A784071F0205FD2EfA` |
| Uniswap v3 NonfungiblePositionManager | `0x73991a25C818Bf1f1128dEAaB1492D45638DE0D3` |
| Uniswap v4 PoolManager | `0x8366a39CC670B4001A1121B8F6A443A643e40951` |
| Uniswap v4 PositionManager | `0x58daec3116aae6D93017bAAea7749052E8a04fA7` |
| WETH | `0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73` |
| Pons V2 launch factory | `0x7eD598BcEf8bd9Edd8C97A195C6d13f40801EC7e` |
| Flap Portal | `0x26605f322f7fF986f381bB9A6e3f5DAb0bEaEb09` |
| Uniswap v2 factory | `0x8bcEaA40B9AcdfAedF85AdF4FF01F5Ad6517937f` |
| PancakeSwap Universal Router | `0x57fc55F719DF19B4b90A03F9D78E1177D002E504` |
| PancakeSwap Permit2 | `0x31c2F6fcFf4F8759b3Bd5Bf0e1084A055615c768` |
| PancakeSwap v3 factory | `0x0BFbCF9fa4f9C56B0F40a671Ad40E0805A091865` |
| PancakeSwap Infinity CL pool manager | `0xeE04c68742e6Bf434bE8039580D2e89BBE55bc6f` |
| Aero SwapRouter | `0x9Ee35Bf1bd69a03c6F0393582030fCe8Bb93D418` |
| Aero CL factory | `0xc63d7338c178e805c544B8f897066bD3BBcBE136` |
| 1inch AggregationRouterV6 | `0x5A705DE8982235a7fa45bB83dCaCf03a211389C7` |
| Sushi RedSnwapper | `0x8E6fD69A77e88ee20Ba4B4fBd59DfCDA3EC0E98A` |
| Lista Lending (Moolah) | `0xE4153Eb04417bE05b8d6B2222E4Cdd8AE674ee76` |
| Kaskad (Aave v3) Pool | `0x91D1D9294a5e735746FA3e68BF88286cA6c485d5` |
| Priors CreditPoolV2 | `0x281210097f0de7A8FB6F87310AF0f089c9C8DE21` |
| Pendle Router v4 | `0x888888888889758F76e7103c6CbF23ABbF58F946` |
| Pendle market factory | `0x544BF81c855AE84c1e8b65d5E38770898D01EeE2` |
| Aero NonfungiblePositionManager | `0x4857DB576eE0e45F10525eC59527BfD10beeC60b` |
| Lighter (ZkLighter) | `0x94bAB9693Ba2f6358507eFfcbd372b0660AFfF9d` |
| USDG OFT (LayerZero) | `0x0d54755f5106BfdB43f7a35f5D49a23F940628d1` |
| Chainlink CCIP Router | `0x06fC836cf9839B1cd891C440A0a45242DA6Ae1c9` |
| ERC-8004 IdentityRegistry | `0x8004A169FB4a3325136EB29fA0ceB6D2e539a432` |

## Repository layout

| Path | What it is |
|---|---|
| `src/` | The core: `MortiseFactory`, `MortiseSetup`, `MortiseRootValidator`, `MortiseGate`, `MortiseSubVaults`, the optional `MortiseTimelock` hook, `MortiseSigner` and `MortisePauseGuard`, `MortiseX402Escrow` for x402 payments, `MortiseDepositRouter`, `MortiseFeeSplitter` and `MortiseBuybackBurner` for its fees, `MortiseGasTanks` and `MortiseExitTanks`, the quantum lock: `LmsVerifier`, `MortiseQuantumLock`, `MortiseQuantumAgent`, `MortiseCosignedAgent`, `MortiseRestoreCounter` and `MortiseQuantumCheck`, Lock v2: `SlhDsaVerifier`, `MortiseQuantumLockV2` and `MortiseQuantumCheckV2`, `MortiseAgentLease` and `MortiseAgentLeaseV2`, and Bellwether: `BellwetherLadder`, `BellwetherCurves`, `BellwetherCheck`, `BellwetherGuard` and `CreatorFeeSplitter`, `MortiseVoterRewards` for the Mortise Bench voter reward, and `MortiseCreditPool` with its hash, `Blake2s`, for private AI credit |
| `src/adapters/` | `UniswapV3Adapter`, `UniswapV3LiquidityAdapter`, `UniswapV4Adapter`, `UniswapV4LiquidityAdapter`, `PonsV2Adapter`, `FlapAdapter`, `MorphoBlueAdapter`, `Erc4626Adapter`, `TransferAdapter`, `WethAdapter`, `AcrossAdapter`, `FamilyTransferAdapter`, `UniswapV2Adapter`, `PancakeV3Adapter`, `PancakeInfinityAdapter`, `AeroSlipstreamAdapter`, `OneInchAdapter`, `OneInchAdapterV2`, `SushiAdapter`, `ListaLendingAdapter`, `AaveV3Adapter`, `PriorsAdapter`, `BeefyAdapter`, `PendleAdapter`, `AeroLiquidityAdapter`, `LighterAdapter`, `LayerZeroOftAdapter`, `CcipAdapter`, `MorphoBorrowAdapter`, `Erc8004Adapter`, `X402Adapter`, `X402PayerAdapter`, `MortiseCallAdapter`, `MortiseCallAdapterV2`, `CreditAdapter` |
| `src/modules/` | `AutomationModule`, `RebalanceModule`, `DcaModule`, `CompoundModule`, and the `ChainlinkPrice` and `ModuleBudget` libraries they share |
| `src/interfaces/` | `IMortise` (actions, plans, call rules, the adapter and module interfaces), `ISafe`, `IApprovals`, `IPqVerifier` |
| `test/` | Foundry tests on a fork of Robinhood Chain mainnet, the red team suite, fuzz tests and the Halmos properties |
| `certora/` | Certora specification, harnesses and configuration for the Gate |
| `script/` | `MortiseDeploy.s.sol`, which deploys Safe7579 v2.0.0 and the Mortise contracts through CREATE2, `CreditDeploy.s.sol`, which deploys the credit pool and its adapter the same way, and `Feeds.sol`, the Chainlink feeds the deposit router starts with |
| `tools/` | Scripts that pinned the dependencies and measured the chain's markets: Morpho bytecode check, market discovery, Uniswap v4 pool ranking; and `check-packages.mjs`, which installs the packed SDK and MCP server in an empty folder and fails unless `npm audit` finds nothing; `lms/`, the Python LMS/HSS reference that reproduces the RFC 8554 test cases and writes the test fixtures; `slh/`, which writes the NIST ACVP SLH-DSA-SHA2-128s vectors into the test fixtures, and the `@noble/post-quantum` signer the Lock v2 tests call through `ffi`; `bellwether/`, which rebuilds the paper's curves and the speed-test curves, proves their orders, writes `BellwetherCurves` and the test vectors, and gives the speed-test point the ladder tests call through `ffi`; `voters/`, which builds the payout of a Mortise Bench vote and the Merkle proofs the voter reward tests call through `ffi`; `credit/`, which signs the notes of the credit pool's tests |
| `sdk/` | `@mortiseagentvault/sdk`, the TypeScript client for owners and agents, with its fork tests |
| `mcp/` | `@mortiseagentvault/mcp`, the MCP server that lets an AI agent act inside one vault, with its tests |
| `agents/tenny/` | Tenny, the agent of Mortise: its Bellwether jobs, the rung job that rents a GPU and pays for it from its vault over x402, the quantum exposure map of Robinhood Chain, its API, and their tests |
| `policy-vaults/` | Policy vaults: the keystore program and its policies on leanVM, the owner's prover, `PolicyStore`, `MortisePolicyKey` and `MortisePolicySetup`, and `RootCheck` and `RootSettle`, the proof's verifier in EVM code, with their tests |
| `private-credit/` | Private AI credit: the rules a session proves and their leanVM program, the prover, `creditd`, the pool's server, and `credit`, the agent, with their tests |
| `lib/` | Dependencies as git submodules, each pinned to a release commit |

## Build and test

Foundry with solc 0.8.28. The tests run against the real contracts on Robinhood Chain mainnet,
never mocks.

```bash
git clone --recursive https://github.com/mortiseagentvault/mortise.git
cd mortise
forge build
ALCHEMY_RPC=<archive-rpc-url> FORK_BLOCK=<recent-block> forge test
```

The fork tests read the chain through `ALCHEMY_RPC` (`rpc_endpoints.robinhood` in `foundry.toml`).
`MortiseAdapters`, `MortisePasskey`, `MortiseFamily`, `MortiseRedTeam` and `MortiseFuzz` fork block
125574635, so the endpoint must serve archive state. `MortiseVault`, `MortiseSecurity`, `MortiseVenues`,
`MortiseDeposit`, `MortiseSubVaults`, `MortiseSigner`, `MortiseAutomation` and `MortiseDeploy` fork `FORK_BLOCK`, any
recent block, except the `MortiseVenues` test of fees earned by a v4 position, which forks block 128318583, where the
live ETH/USDG pool still had the depth its 1 ETH sale needs. `MortisePancakeInfinity` always forks its pinned block:
the live WETH/USDG pool has since lost its WETH side.
`MortiseUniswapV2`, `MortisePancakeV3`, `MortiseAeroSlipstream`, `MortiseOneInch`,
`MortiseSushi`, `MortiseListaLending`, `MortiseAaveV3`, `MortisePriors`, `MortiseBeefy`, `MortisePendle`,
`MortiseAeroLiquidity`, `MortiseLighter`, `MortiseLayerZeroOft`, `MortiseCcip`, `MortiseMorphoBorrow`,
`MortiseErc8004`, `MortisePauseGuard`, `MortiseX402`, `MortiseX402Payer`, `MortiseCompound`, `MortiseOneInchV2` and `MortiseCredit` fork `FORK_BLOCK` when it is set,
otherwise the block pinned in each suite. `MortiseQuantumLock`, `MortiseQuantumAgent`, `MortiseQuantumCheck`,
`MortiseGasTanks`, `MortiseFeeBurn`, `MortiseAgentLease`, `MortiseExitTank`, `MortiseCosignedAgent`,
`MortiseQuantumLockV2`, `MortiseQuantumCheckV2`, `MortiseTanksV2`, `BellwetherLadder`, `BellwetherGuard`,
`CreatorFeeSplitter`, `MortiseCallAdapterFork`, `MortiseAgentLeaseV2`, `MortiseCallAdapterV2Fork`, `MortisePonsCreatorVault` and `MortiseVoterRewards` fork `FORK_BLOCK`;
`MortisePonsAnyLaunch` forks `FORK_BLOCK` and takes the Pons v3 launch to test in `PONS_TOKEN`; `MortiseCallAdapterLive` always forks block
134754112, the block of its bot's first report; `MortiseLms`, `MortiseRestoreCounter`,
`SlhDsaVerifier`, `MortiseCallAdapter`, `MortiseCallAdapterV2`, `BellwetherCheck`, `MortiseVoterTree`, `MortiseCreditPool`, `MortiseCreditDeploy`,
`MortiseCreditPoolGas` and `MortiseCreditPoolInvariant` need no fork. The Lock v2 suites sign SLH-DSA
messages with `tools/slh/sign.mjs` through `ffi`,
so run `npm install` first; the `BellwetherLadder` suite calls `python3` the same way. The URL may carry an API
key; nothing in the tests prints it.

```bash
FOUNDRY_PROFILE=halmos halmos --forge-build-out out-halmos --match-contract 'MortiseHalmosTest|MortiseHalmosVenuesTest|MortiseHalmosSubVaultsTest|MortiseHalmosAutomationTest|MortiseHalmosQuantumTest|MortiseHalmosQuantumAgentTest|MortiseHalmosLeaseTest|MortiseHalmosExitTankTest|MortiseHalmosCosignedAgentTest|MortiseHalmosRestoreCounterTest|MortiseHalmosLockV2Test|MortiseHalmosX402PayerTest|MortiseHalmosCallAdapterTest|MortiseHalmosLeaseV2Test|MortiseHalmosCallAdapterV2Test'
FOUNDRY_PROFILE=halmos halmos --forge-build-out out-halmos --match-contract BellwetherHalmosTest --solver-timeout-assertion 0
certoraRun certora/confs/MortiseGate.conf
```

| Suite | What it covers |
|---|---|
| `MortiseVault.t.sol` | Vault creation, ECDSA and passkey roots, user operations through EntryPoint v0.7, the sealed Safe owner path |
| `MortisePasskey.t.sol` | WebAuthn root keys: wrong key, wrong operation, missing user verification, registration assertions, malleated signatures, a two-of-three root mixing a passkey with ECDSA keys |
| `MortiseAdapters.t.sol` | Swaps ETH to USDG and USDG to USDe on Uniswap v4, supply and withdraw on Morpho Blue, limits, swap rates, root withdrawal without the Gate |
| `MortiseFamily.t.sol` | Linking, unlinking, one-level families, transfers to parent and siblings, a removed Gate ending the family |
| `MortiseRedTeam.t.sol` | 34 tests, 29 of them attacks on the Gate: forbidden targets, calls outside the rules, undeclared ETH and tokens, leftover approvals, reentry, replayed operations, ERC-1271 on every path |
| `MortiseFuzz.t.sol` | Random plans against the Gate's rules and the adapters' recipients |
| `MortiseVenues.t.sol` | Uniswap v3 swaps through the declared pool, a Long.xyz token through its v4 hook, Pons V2 curves paid in ETH and in USDG, a taxed Flap token, Uniswap v4 liquidity opened, increased with earned fees, reduced and closed inside the price band, open trading held by limits and by rates set in either direction or on the WETH twin, floors per 1e36 rounded up on the Uniswap v3, Pons and Flap adapters, ETH a v4 pool does not take coming back to the vault, DCA runs only by its keeper and on schedule |
| `MortiseDeposit.t.sol` | The deposit fee and its 7-day raise window, the per-vault limit counted by Chainlink feeds, stock feeds over a weekend, an old feed with no limit set, a removed feed, tokens without a feed accepted and not counted, a token without a feed unable to fill another vault's limit, a USDG price just past its 24-hour heartbeat still counted, and every feed logged at deployment |
| `MortiseSecurity.t.sol` | Multisig roots, guardian recovery, agent expiry, the pause button, and the timelock: every widening change refused without a schedule, opening trading included, scheduled changes run once in their window, tightening and withdrawals to registered addresses at once, positions (ERC-721) out to registered addresses at once, a stolen root that cannot drain the vault or outrun the guardians, nor remove the timelock through a signed message, nor make the vault pay gas through a zero paymaster |
| `MortiseSubVaults.t.sol` | Sub-vaults created at their predicted address and linked, set up and funded in one root operation, run only by their parent, out of reach of the parent's agents, never able to change their own modules (multi-type installs included), only real sub-vaults marked, merged back by sweeping, and the parent's timelock letting sweeps, tightening and positions coming back run at once while every widening waits |
| `MortiseSigner.t.sol` | ERC-1271 with ERC-7739: the vault's domain served through the vault, PersonalSign and TypedDataSign valid only for the vault they name, multisig roots with their threshold, no signing without the module or by a sub-vault, never a user operation, the same verdict as Solady's ERC-7739 implementation, and digests checked against the ERC-7739 text |
| `MortiseAutomation.t.sol` | Transfers only to listed recipients, wrapping and unwrapping, Across deposits only on listed routes and at their rate, deposits and withdrawals on a Morpho vault, a Uniswap v3 position opened, increased, reduced, collected and burned inside the price band, recurring transfers on schedule, take-profit and stop-loss cancelling each other, price conditions with stale and broken feeds, auto-compounding above a reserve, tasks sharing the balance and the module's limit, rebalancing back to target with an oracle minimum and within the limit |
| `MortiseDeploy.t.sol` | The deployment script: every contract at its CREATE2 address and wired to the others, Safe7579 at its canonical address, Bellwether's ladder, splitter and guard wired to each other and to the live pause guard, the x402 payer wired to the Gate and USDG, the call adapter factory reading the Gate and creating an adapter at its predicted address, the second 1inch adapter, lease factory and call adapter factory wired to the Gate, that factory's reserved targets in the order of the Deployment struct with the buyback burner and fee splitter left out, a keeper for the burner created and real leases and tanks refused as targets, a working vault from the deployed factory, Lock v2's second check wired with no first check, counting a Lock v2 guardian and not a first-lock one, a second run that changes nothing, every contract of the mainnet deployment found at the address its current code gives (by CREATE2, or through the quantum lock that creates it), so its code is unchanged, a run with other router values stopped before a second router, no vault or sub-vault left behind if created before Safe7579 exists, and vaults created straight through the Safe proxy factory still recognised |
| `MortiseUniswapV2.t.sol` | Uniswap v2 swaps from ETH to USDG and back on the WETH/USDG pair, paid to the vault within the limit and the swap rate, no allowance left, a swap below the rate refused |
| `MortisePancakeV3.t.sol` | PancakeSwap v3 swaps from ETH to USDG and back, no ETH left in the router, no allowance left, a swap below the rate refused |
| `MortisePancakeInfinity.t.sol` | PancakeSwap Infinity swaps from WETH to USDG and back on a CL pool, no allowance left, a swap below the rate stopped inside the router |
| `MortiseAeroSlipstream.t.sol` | Aero swaps from ETH to USDG and back, no ETH or WETH left in the router, a WETH swap with ETH parked in the router still spending its approval, a swap below the rate and an unlisted pool refused |
| `MortiseOneInch.t.sol` | 1inch `swap` and `unoswap` from ETH to USDG and back paying at least the swap rate; outputs sent elsewhere, a minimum below the rate, an unpriced pair, other router functions, Permit2, no-wrap and v3 hop flags, a wrong ETH amount or layout, a misdeclared output token and a pool that lies about its reserves refused; a route that keeps part of the output still paying the rate |
| `MortiseOneInchV2.t.sol` | 1inch `swap` from ETH to USDG and back against the live router, paying at least the swap rate; `unoswap` refused even on a real pool; outputs sent elsewhere, flags, a wrong ETH amount, output token or layout, a minimum below the rate and an unpriced pair refused; a route that keeps part of the output still paying the rate; an executor that keeps the input and has the x402 escrow refund the vault unable to pass the refund off as output |
| `MortiseSushi.t.sol` | Sushi `snwap` from ETH to USDG and back paying at least the swap rate; outputs sent elsewhere, a minimum below the rate, an unpriced pair and a zero amount refused; a route that keeps part of the output still paying the rate |
| `MortiseListaLending.t.sol` | Supply and withdraw on the Lista USDG market, no allowance left, an unlisted market refused |
| `MortiseAaveV3.t.sol` | Supply and full withdrawal on Kaskad with a limit on USDG only, the aToken held by the vault, an unlisted asset refused |
| `MortisePriors.t.sol` | Lending to Priors and withdrawing within the seven-day hold, a listed identity accepted by the adapter; repaying another account's loan and borrowing on an unlisted identity refused, even with open markets |
| `MortiseBeefy.t.sol` | A Beefy CLM deposit, the CLM shares into and out of the Beefy vault, the CLM withdrawn after the gauge lock with both tokens back, no allowance left, an unlisted target refused |
| `MortisePendle.t.sol` | Buying PT, selling half before maturity and redeeming the rest after, no allowance left; a redeem before maturity, a contract that is not a Pendle market and an unlisted market refused |
| `MortiseAeroLiquidity.t.sol` | An Aero position opened inside the price band, reduced and burned, owned by the vault, no allowance left, an unlisted pool refused |
| `MortiseLighter.t.sol` | A USDG deposit to Lighter naming the vault as the account owner and charged to the limit; withdraw and claim with nothing on Lighter and a deposit over the limit refused |
| `MortiseLayerZeroOft.t.sol` | A USDG send to Ethereum with the fee paid in ETH and charged, the packet naming the listed recipient; an unlisted route, a fee above the route's maximum and a send over the limit refused |
| `MortiseCcip.t.sol` | A LINK send to Ethereum with the fee paid in ETH and charged, the message naming the listed recipient; an unlisted route, a fee above the route's maximum and a send over the limit refused |
| `MortiseMorphoBorrow.t.sol` | USDe supplied as collateral and USDG borrowed under a 50% ceiling, partial and full repayment with interest, the collateral withdrawn, no allowance left; a borrow or withdrawal above the ceiling, an unlisted ceiling (even with open markets), a ceiling at or above the LLTV and a repayment with no debt refused |
| `MortiseErc8004.t.sol` | An identity registered with the vault as owner and agent wallet, its URI and metadata updated, the adapter limited to registering and updating; the agentWallet key, another account's identity and an unlisted registry refused |
| `MortisePauseGuard.t.sol` | A watcher pausing and only the root unpausing, anyone pausing once the ETH price leaves its bounds and again after an unpause; strangers, a price inside the bounds, a stale feed, a guard that is not the vault's pauser and bad bounds refused |
| `MortiseX402.t.sol` | A server collecting a payment through USDG's `transferWithAuthorization` in both signature forms, with the escrow as the ERC-1271 payer; an uncollected payment back to its own funder after the deadline; a larger amount, another recipient, a late collection, cancel and receive calls, a reused nonce, a window over a day, a payment to the escrow itself, an unlisted payee (even with open markets) and a payment over the limit refused |
| `MortiseX402Payer.t.sol` | A one-time key funded with exactly what its signed USDG authorization pays a listed payee, collected by a server in both signature forms; an uncollected payment sent back to the vault with the key, the same key paying again once empty; a payee not listed (even with open markets), a value over the limit or the cap, another recipient, value, window, key or domain, a malleated, high-s, zero or malformed signature, a used nonce, a window over a day, a key with code or a balance, the vault or the payee as the key, and one key twice in one execute refused |
| `MortiseCompound.t.sol` | A Uniswap v3 WETH/USDG position earning fees from real swaps: the fees collected, then only the fees deposited back, cut to the limit; rounds closed without a deposit after the hour, below the least amounts, with fees in one token only and with dust left by the limit; another keeper, an adapter the module may not use and bad positions refused |
| `MortiseLms.t.sol` | The LMS/HSS verifier: RFC 8554 test cases 1 and 2, HSS vectors at the Mortise parameters from the Python reference with their gas, every fifth byte of a signature flipped, a wrong message, key or length, a leaf index out of range, and random bit flips |
| `MortiseQuantumLock.t.sol` | The quantum lock: the Solidity test signer equal to the Python reference, a vault born locked running hybrid operations, either signature wrong, indices only going up and spent by a failed call, the reserved indices only rotating, a rotation scheduled through the timelock inside the reserve, DELEGATECALL refused directly, through the vault's `execute` and through Safe7579, Safe self-calls, a temporary executor, the sub-vault module as a child and a module's onInstall or onUninstall called directly, alone or together, marking the vault for good while the lock's own modules do not, a direct onUninstall right before reinstalling the sub-vault module or the timelock clearing what an agent left without marking it, and only there, the lock refusing a root from a vault that does not list it, the lock's removal marking it, key changes voiding approvals, paymaster-only kept under a hook, an ECDSA vault moved to the lock in one operation, the signer answering only approved digests, recovery replacing both keys, voiding approvals and refusing a used key, and the timelock on the lock |
| `MortiseQuantumAgent.t.sol` | The quantum agent: acting through the Gate, spending the index of a refused call, refusing an expired call, the Gate getting exactly the signed gas from the least accepted gas limit to 64 above it (call sizes up to 60 KB, the Gate cold), a refusal with 1 MB of reason recorded with its first 1 KB, only the named relayer submitting, and rotating in its reserve |
| `MortiseQuantumCheck.t.sol` | The on-chain lock check: a vault born locked reported locked and a migrated one not, the lock's own modules and its timelock keeping it locked, a parent named while the sub-vault module is not installed ignored, and refusals for a tainted vault, a pending recovery (one approved through a guardian's unlocked window included), a parent named through a direct module call, a sub-vault guardian, an old validator, another executor, a Safe owner, another fallback handler, a parent, and a contract that only answers like a vault; guardians (mutual ones included) and sub-vaults followed |
| `MortiseGasTanks.t.sol` | Gas tanks: a root operation paid from the vault's own tank, also with paymaster-only mode and the timelock installed, and a hybrid-signed operation of a vault born locked; another vault's operation, a cost over the per-operation cap, a day over the daily cap and a new day starting from zero, yesterday's or tomorrow's day refused by the EntryPoint, a stale day, malformed paymaster data and a deploy refused; who may freeze, anyone while paused, a frozen tank paying only the way back and only within the caps, a lift refused while paused, a quantum recovery stopping the tank by itself until it is cancelled; withdrawals to the vault, to a registered address at once under the timelock, and to the vault or a change of caps only once scheduled; the pauser or a guardian emptying the tank into the vault, after which a key holder can spend nothing from it, and replacing the guardians paid while a quantum recovery is pending |
| `MortiseFeeBurn.t.sol` | The fee splitter and buyback burner against the live router, PoolManager and MORTISE pool: a deposit fee split 70/30 to the wei, MORTISE bought in its Pons pool and burned with the supply falling by exactly that amount, MORTISE fees burned and never sold, WETH unwrapped, USDG converted at no less than 97% of its Chainlink value, a token without a feed converted only in its Pons pool at or above the owner's minimum, and the deployed contracts paying the live research vault, with the buyback run by their owner, the admin vault; a buy below its minimum, a swap losing value, a pool for another token, strangers and a direct call to the swap callback refused |
| `MortiseAgentLease.t.sol` | Agent leases against the live Gate, quantum lock, quantum factory, timelock, quantum check, WETH adapter and automation module, on a vault born locked: the lease acting as the agent with the Gate's limits charged to it, the operator's own key refused by the Gate and anyone else refused by the lease, a lease never renewed or no longer renewed refused, renewals starting again from now and cut to MAX_AHEAD, values out of order, spent, from another lease's chain, or from a lease that differs in its step, its kill value or its factory refused, a bad value after a good one undoing both, a copied renewal running only what the owner revealed, the kill value and the vault ending a lease for good, Gate.setAgent(lease, 0) cutting it off, naming and end() waiting for the timelock while renewals and the cut-off do not, the lease as an automation keeper, a lease named before it exists, its terms checked, no ETH taken, the vault still locked and unmarked, and the gas of a renewal |
| `MortiseAgentLeaseV2.t.sol` | The agent lease suite on the second lease factory, plus `Gate.setAgent(lease, 0)` stopping the lease's module triggers too, and a lease the vault never named unable to trigger |
| `MortiseExitTank.t.sol` | Exit tanks against the live Gate, quantum lock, quantum factory, timelock, pause guard and gas tanks, on a vault born locked with the timelock: the owner's exit paid while the vault is paused, a hostile watcher ended in one operation, a stolen root key getting nothing but the way out, the owner's cancels paid, a hostile recovery cancelled, a guardian who keeps approving removed, every way out accepted and everything else refused, the calls read as Safe7579 runs them, destinations following the timelock, the caps and the day, the tank's shape, and a tank created, filled and emptied into the vault |
| `MortiseCosignedAgent.t.sol` | Co-signed quantum agents against the live Gate, quantum lock and quantum factory: acting only with both keys, the phrase alone unable to rotate the key or replace the co-signer, the co-signer replaced with both keys, rotation in the reserve, the deadline and the signed gas, the factory and constructor checks, Gate calls only, the Gate getting exactly the signed gas, and a long refusal kept to its first 1 KB |
| `MortiseRestoreCounter.t.sol` | The restore counter: its step hash as documented, restores numbered in order down the chain, every value but the next refused, anchors kept apart, a chain bound to one counter on one chain, and the first restores of a full-length chain |
| `SlhDsaVerifier.t.sol` | The SLH-DSA verifier: the NIST ACVP test vectors for SLH-DSA-SHA2-128s through the internal and the pure external interface, its parameters, malformed signatures and keys refused, and unsupported parameter sets refused at deployment |
| `MortiseQuantumLockV2.t.sol` | Lock v2: the verifier agreeing with an independent signer, vaults born with HSS, SLH-DSA and both, a missing, extra or wrong part refused, HSS indices only going up and the reserved ones only changing keys, a switch from HSS to SLH-DSA alone, a new HSS key starting after its proof's leaf, missing, wrong and reserved-leaf proofs refused, an expired proposal refused, no HSS rotation while a change is pending, signatures with fewer parts and invalid keys refused, keys never reused, cancels by the root and by a guardian, a key change ending a recovery and its approvals and a recovery ending a pending change, a scheduled key change running in the reserve, the signer answering approved digests on an SLH-DSA vault, and the lock's removal or the sub-vault module as a child marking the vault |
| `MortiseQuantumCheckV2.t.sol` | The Lock v2 check: each scheme reported locked; an unapproved verifier, a pending change to one, a tainted vault and a pending recovery not; guardians required to be locked, a first-lock guardian counted through the first check, and wrong wiring refused |
| `MortiseTanksV2.t.sol` | The Lock v2 tanks: a gas tank paying a Lock v2 vault's operations, the exit tank paying the cancel of a recovery, a Lock v2 guardian freezing the tank, and a pending Lock v2 recovery halting it |
| `MortiseCallAdapter.t.sol` | Call adapter plans against a real Gate, with no chain: the call list fixed at creation and read back as listed, a market per function, calls that hand over assets, ownership, roles or upgrades and common call wrappers refused at creation, a function off for a vault until that vault turns it on (open markets turn none on), argument limits (equal, at most, ranges, signed, the vault's own address), ETH per call, several calls in one action, tokens measured for the vault that listed them, a minimum interval shared by every entry of a function, and the factory creating each configuration once at its predicted address |
| `MortiseCallAdapterLive.t.sol` | A protocol contract whose admin rights a Mortise vault holds on mainnet, at the block of its keeper's first call: the contract owned by a vault on Lock v2 with nothing pending, the adapter, lease and Gate set up as listed, the first report landed, the real operator reporting again inside the limit and refused over it, off the list, with its own key on the contract or the Gate, and once the lease runs out; anyone else refused by the lease |
| `MortiseCallAdapterFork.t.sol` | Admin rights of real Robinhood Chain contracts moved to a vault born locked with Lock v2 (wallet key, HSS and SLH-DSA): Ownable2Step owners, AccessControl admins, a UUPS factory owned by a Safe, a ProxyAdmin and a beacon with single-step owners, and the roles of a TimelockController that owns a ProxyAdmin; in each, the old owner refused, an admin call or upgrade run from the root and the rights handed back; operations signed with the wallet key alone refused. A keeper bot acting through an agent lease, the live Gate and the adapter, refused outside its list, too soon or after its lease ends, and paused by Bellwether while the root keeps working; the gas of both paths |
| `MortiseCallAdapterV2.t.sol` | The call adapter suite on the second factory, with no chain, plus Mortise contracts on the factory's list, instances that name the Gate and tanks of a listed tank factory refused as targets, signed bounds accepted only as ranges, pinned offset and length binding a dynamic argument, and all 96 refused functions by signature |
| `MortiseCallAdapterV2Fork.t.sol` | A keeper bot for the live buyback burner, taken over by a vault born on Lock v2, through `MortiseCallAdapterV2` and `MortiseAgentLeaseV2` from the factories the deployment script makes: the listed calls within their limits and interval, the bot stopped when the lease runs out or the agent is removed, calls outside the list and the burner's `transferOwnership` refused, the Gate and the lease refused as targets, and Bellwether pausing the bot but not the root |
| `MortiseHalmos.t.sol` | 24 symbolic properties: settings isolation (open trading included), reinstall, family structure, adapter recipients, the validator and the calls it accepts, guardian recovery, the pause button, agent expiry, the timelock schedule |
| `MortiseHalmosVenues.t.sol` | 7 symbolic properties: an open floor waives only a rate missing in both directions, the deposit fee never above 50 bps, a raise only after 7 days and before it lapses, lowering at once, only the owner sets the fee, DCA runs only for its keeper and when due, using up one run each time |
| `MortiseHalmosSubVaults.t.sol` | 10 symbolic properties: a sub-vault never calling itself, Safe7579 or the module, one level only, no self or zero parent, only the parent runs a sub-vault, the timelock running a sub-vault call at once only when it returns funds or tightens, signature digests bound to their vault, no signature without a root, the signer never validating a user operation |
| `MortiseHalmosAutomation.t.sol` | 6 symbolic properties: a task runs only for its keeper and when due, using up one run each time, one task per group, an amount taken from the balance above the reserve and within the limit, two tasks never planning more than the balance or the limit between them, transfers only to listed recipients, bridges only on listed routes |
| `MortiseHalmosQuantum.t.sol` | 6 symbolic properties: a quantum key never accepted twice by a vault, reinstalls included, only the vault rotating its key, approved digests voided by an uninstall and never counted for another vault, a zero key refused at install and rotation, a root operation whose call type is neither single nor batch never validating, and the mark of a removed lock staying for good |
| `MortiseHalmosQuantumAgent.t.sol` | 1 symbolic property: a quantum agent refusing a signature of the wrong length without spending an index |
| `MortiseHalmosLease.t.sol` | 8 symbolic properties of an agent lease, the renewal ones for any step and lead the contract accepts: the next value always accepted, the lease then ending one step past the later of its old end and now, cut to MAX_AHEAD, and the tip sent again changing nothing; a renewal never past MAX_AHEAD from now, never shortening the lease and moving the tip only to its preimage; a renewal of two values following the chain or skipping a value already revealed; any other value refused; the operator acting only while the lease is live, an ended lease staying ended whatever is called, the kill value only by its preimage, and only the vault ending it |
| `MortiseHalmosLeaseV2.t.sol` | 9 symbolic properties: the 8 lease properties on the second lease, and a trigger refused whenever the Gate does not name the lease as a live agent |
| `MortiseHalmosExitTank.t.sol` | 12 symbolic properties of an exit tank: a charge always within both caps, only the tank charging, only the vault setting its caps and withdrawing, ETH, tokens and ERC-721s leaving only to a registered destination, pausing only its own vault, agents only switched off and the pauser only removed, watchers only removed, ETH refused with the unpause, unfreeze, cancel and guardian calls, guardians only removed all at once, and a scheduled ETH send or pause never paid while a scheduled unpause or cancelled recovery is |
| `MortiseHalmosCosignedAgent.t.sol` | 3 symbolic properties: anyone but the co-signer refused before anything is read, a signature of the wrong length refused without spending an index, and an agent created only with a Gate and a co-signer |
| `MortiseHalmosRestoreCounter.t.sol` | 2 symbolic properties: a restore numbered only for the next value of its chain, and other chains left untouched |
| `MortiseHalmosLockV2.t.sol` | 9 symbolic properties of Lock v2: a key never installed twice, only the vault proposing or rotating keys, a change applied only within its window, a cancelled proposal never applied, no HSS rotation while a change is pending, a post-quantum key always required, a key change voiding approved digests, only single and batch call types validating, and the mark staying for good |
| `MortiseHalmosX402Payer.t.sol` | 2 symbolic properties: a market names exactly one payee and one limit, and a plan exists only for a listed payee within its limit and funds the signing key with exactly the signed value |
| `MortiseHalmosCallAdapter.t.sol` | 11 symbolic properties: every planned call staying inside the adapter's list for each kind of listed function (a function listed twice and a plain ETH send included), two calls in one action each staying inside it, a vault's added tokens measured, and the minimum interval holding, with one clock for a function listed twice |
| `MortiseHalmosCallAdapterV2.t.sol` | 11 symbolic properties: the call adapter properties on the second adapter, created through its factory |
| `BellwetherLadder.t.sol` | The ladder with the live Chainlink ETH/USD feed: every curve checked at deployment and bad curves refused, small rungs falling and recorded, reveals only of commitments from an earlier block, the earliest commitment winning within the window and a copier of a reveal unable to win, wrong answers refused, rewards following the share table and capped in USD at 144 and 160 bits, a stale or missing price stopping only the capped rewards, one claim after the window, a refusing or reentrant recipient owed instead, sealed points equal to the Python reference for either root, the seal window following the block hashes, time counted from the opening, the one-day answer window, the fastest time kept, and the signal from rungs and tests, never going down |
| `BellwetherCheck.t.sol` | The on-chain point check against an independent Python implementation on 3,128 vectors, and 51 vectors where a wrong curve order never makes it accept a target |
| `BellwetherGuard.t.sol` | The guard against the live Gate, pause guard and both quantum locks: joining keeping a vault locked, a pause at the chosen level once per signal level, a vault that chose the alert level paused sooner, the root still moving funds while paused, levels and settings per vault, and no live adapter able to change them |
| `MortisePonsCreatorVault.t.sol` | A Lock v2 vault as the creator fee recipient of the live MORTISE launch on Pons v3: the live factory, escrow and hook, the recipient moved to the vault, real trades and a real fee sweep credited to it, a keeper on a lease claiming ETH and the launch token through a call adapter that lists the claims only, any other claim refused, the keeper refused any other adapter, one that lists the recipient move included, the root moving the recipient and switching the buyback, the Pons owner's redirect, and the root still claiming once the keeper stops |
| `MortisePonsAnyLaunch.t.sol` | The same creator fee vault on any live Pons v3 launch with a wallet as its recipient, quoted in ETH or in an ERC-20: the move from the creator, a real sweep claimed by the keeper, every listed asset claimed in full, the keeper held to the claims and refused an adapter that lists the recipient move, and the root moving the recipient and switching the buyback |
| `CreatorFeeSplitter.t.sol` | The splitter against the live Pons fee escrow, launch factory and MORTISE launch: the recipient switch, a real fee sweep credited and split, 10% reaching the ladder, only what each claim brings split and the rounding going to the launch wallet, ETH only from the escrow, a refusing payee owed without blocking the other and paid once it accepts, a reentrant payee unable to split twice, tokens forwarded whole, and the 30-day move only by the launch wallet, with its cancel |
| `MortiseVoterRewards.t.sol` | The voter rewards against the live creator fee splitter and Pons fee escrow: `run()` moving exactly 10% of each claim into the pot, an empty credit doing nothing, a shortfall recorded without a reserve and covered by a deposit, a claim made straight on the splitter added once, only the launch wallet funding, withdrawing the reserve and managing, a round from root to payouts, a veto returning the pot and a fixed root paying, a wrong total unable to pay more than the round, a refusing voter owed while the others are paid, unpaid shares back in the pot after 30 days, the bot's tree for many voters, a reentrant voter guarded, and the tree tool's proofs verified with solady |
| `BellwetherHalmos.t.sol` | 10 symbolic properties: the split exact to the wei, ETH only from the escrow, only the launch wallet announcing, cancelling or executing a move, a move only after 30 days and never to zero or the splitter, the point check refusing a scalar outside the group, a target or a base off the curve, and the guard pausing only at the chosen level and once per signal level |
| `certora/` | 9 rules, all verified on this code: the call, approval, limit and swap checks (open trading included), settings changed only by their own vault, family links never ahead of their parent and ended by a removed Gate |

The SDK and the MCP server are tested the same way, on a fork of mainnet with the deployed contracts, and
need Node.js 22.6 or later and `anvil`:

```bash
npm install
npm run build
FORK_RPC=<rpc-url> npm test
npm run check:packages
```

| Suite | What it covers |
|---|---|
| `sdk/test/flow.test.ts` | A vault created by its first user operation, Gate settings, an agent wrapping ETH and swapping on Uniswap v3 within its limits, errors by name, two-of-three and passkey roots, the timelock with a paymaster, sub-vaults, DCA, the deposit router, market ids against the adapters, sends stopped before they go out |
| `sdk/test/coverage.test.ts` | Install failures named, a mixed passkey and ECDSA root, guardian recovery, root rotation, the deposit quote against the router, every remaining adapter encoder against its adapter, the automation and rebalance encoders, the gas-estimation signature for the members that sign |
| `sdk/test/added.test.ts` | The adapters added after the first deployment: every encoder against its adapter's plan and every market id against its contract, the compound encoder, the pause guard with a watcher, and an x402 payment through the escrow settled by the official `@x402/evm` facilitator; 1inch through `OneInchAdapterV2` with its `swap` call only, and Sushi no longer an action |
| `sdk/test/quantum.test.ts` | HSS signatures and phrase keys against the Python reference; the index store: no index twice, the 64-index lead, one contract per key, a crashed lock refused, a restore replacing only a record it starts past, rotation-only indices; a vault born locked running root operations checked by the deployed lock; calls the lock would refuse, that would taint the vault or remove the lock, and operations the vault cannot fund, never signed; the gas tank paying within its caps, frozen by a guardian and paying the way back, emptied and refilled; key rotation, refused before anything is signed when the new key belongs to another contract, sent directly, in a batch or scheduled on the timelock; a recovery to a key the vault held, never approved; module removals of a type outside 1 to 4, never signed, directly or scheduled on the timelock; restores numbered on chain; a quantum agent acting through its relayer, with an unfunded relayer and a stopped send costing no index; no new agent made with the HSS key alone and none named in the Gate; a co-signed agent taking over from it in one root operation, refusing every sender but its co-signer, and changing co-signer with both keys; the migration of an ECDSA vault; the exit tank paying the owner's withdrawal and the scheduled resume while the vault is paused and its gas tank emptied |
| `sdk/test/restore.test.ts` | Restore numbering on a local chain with the built `MortiseRestoreCounter`: the SDK's hash chain matches the contract's, numbers from any funded account, two restores at once and a legacy restore in the same block getting distinct numbers, the move from SDK 0.3's legacy account (older records retire, the legacy key stops counting), a 0.4 restore retiring 0.3 records before and after it, a sender without the ETH for all three transactions refused before anything is sent, and a later restore numbered from the logs alone |
| `sdk/test/restore-pruned.test.ts` | Restores on a node that keeps only recent state: a restored record keeps signing, a new key's record starts, and a later restore refuses before sending anything |
| `sdk/test/codehash.test.ts` | The code hashes the SDK tells quantum agent versions by, recomputed from the built contracts with the Gate filled in, with no chain |
| `sdk/test/lease.test.ts` | Agent leases on a local chain with the built `MortiseAgentLeaseFactoryV2`: the SDK's terms, kill hash, address and renewal hashes against the contract, a chain of its own for every change of terms, a lease that starts expired and runs one step per value never past its limit, only for its operator, the kill value, lease numbers taken from the lowest free one and never two named at once, an ended lease refused, and a trigger refused while the Gate does not name the lease; `agentCalls` defaults for ECDSA and quantum agents; the hex form of a quantum key |
| `sdk/test/lockV2.test.ts` | Lock v2 on a fork: SLH-DSA keys from the phrase verified by the deployed verifier; vaults born with HSS, SLH-DSA or both signing root operations; calls Lock v2 refuses never signed; key changes proposed with proofs of possession, cancelled, proposed again and applied by anyone; a cancelled proof's key never installed at once or by another vault; the HSS key replaced at once with the phrase's next key; the v2 gas and exit tanks; the check the SDK reads counting only Lock v2 guardians, and a first-lock vault never named one, directly or through the timelock; a recovery never approved or applied for a key the vault held, one a pending change names, one whose proof of possession this vault already took or one that already belongs to a vault, and a recovery with new keys applied after the delay; module removals of a type outside 1 to 4, never signed, directly or scheduled on the timelock; an Aave grant and a borrow on its pool in one operation, never signed |
| `sdk/test/callAdapter.test.ts` | Call adapters: the refused list, the reserved Mortise targets and the creation checks against the V2 contract and the live factory, dynamic arguments with their offset and length words pinned, each bad list refused by the deployed factory with the constructor's own error; on a fork the live keeper adapter from the first factory, at the address that factory predicts, its bot acting through its lease; a new keeper run inside its value, interval, argument and cap limits, directly and through a lease that acts only while renewed; a protocol contract handed to a vault in two steps; a first-factory adapter that calls a Mortise contract, and an adapter with no code, never given to an actor |
| `sdk/test/review.test.ts` | The owner checks: a recovery delay that must outlast the timelock's, a cap whose new period resets what was used, and on a fork access to the retired adapters found and taken away, a keeper cut off from its vault and its module in one operation that runs at once under the timelock, a V2 lease whose module stays on, and lease versions told apart by their factory |
| `sdk/test/aave.test.ts` | Aave borrowing and the Aave adapter kept apart on one vault, on a fork against Kaskad: the adapter not given to an actor while the vault owes the pool or has a credit delegation open there, directly, through the vault's own execute, as a sub-vault or scheduled on the timelock, and given once the delegation is taken back to zero; a grant and a new debt never in one operation, now or scheduled; no borrow, packed borrow, flash loan left as a debt or credit delegation while an actor may use the adapter, also for a sub-vault through `subVaults.exec`; a flash loan repaid in the same call, the same function on another contract and a borrow for another account let through; a scheduled borrow read after the access taken away in the same operation; a call adapter function that borrows or changes collateral on the pool never turned on, judged as the operation leaves it, and one turned on before stopping a borrow until it is turned off; the borrow sent once the access is taken away in the same operation |
| `sdk/test/schedule.test.ts` | Root calls read back with no chain: every kind decodes to what was encoded, a scheduled module removal of a type outside 1 to 4 refused on its own, inside an execute, one schedule down, or on a Mortise timelock installed in the same operation, unreadable or too deeply nested schedules refused only when strict; the Aave check reading nothing for a call that grants nothing and opens no debt, revokes and zero credit delegations included, and refusing nested calls it cannot read: the vault's own execute more than three deep or in delegatecall mode, a sub-vault batch that does not decode, scheduled data that is not a root call, a call through the vault's Safe module or transaction path |
| `sdk/test/request.test.ts` | Vault and change requests with no chain: a signed link read back to the same request and signer, the canonical text, a tampered link recovering another signer, expired, future and malformed links refused, every field checked (the owner is not the agent, duplicate caps and floors, the zero address read as ETH), the market kinds, and lease numbers inside their range and different per vault |
| `sdk/test/selfrun.test.ts` | A vault whose root an agent holds, on a fork: set up before the 14-day timelock with a human guardian, pause watcher and destination; a recovery delay under 7 days refused; tightening, sending to the human and the human's pause at once; widening, other recipients and Bellwether changes refused unless scheduled, and a scheduled cap widening run after 14 days; an attacker with every agent key losing to the guardian's recovery, each old key refused and the schedule cancelled |
| `mcp/test/selfrun.test.ts` | The server creating and running its own vault over stdio: refused settings (a recovery not shorter than the timelock, a contract as the human), the plan first, the vault with its guardian, watcher, destination and timelock, work inside the cap, a tightening at once and a widening scheduled, run after the delay, a mixed change split, an expired schedule set again, the agent renewed, an adapter removed at once and re-adding it scheduled and cancelled, funds to the human, the tank filled, any root call listed, read, tightening at once and widening scheduled, every schedule cancelled, the tank's limits scheduled and its ETH sent to the human, a restart keeping the owner tools, `MORTISE_OWNER_TOOLS=off`, no `mortise_request_change`, and no key or phrase in any output |
| `mcp/test/server.test.ts` | The server over stdio with the official MCP client: refused key files, root keys, guardian keys and parent root keys, tools inside the limits, RPC keys never shown, answers within the host's time limit, a sent transaction never reported as failed, the added adapters, an x402 payment through the escrow, an operator acting through its agent lease until the renewals stop, call adapter functions run by signature and checked against the adapter's list before anything is signed, a lease address in the wrong letter case named as such |
| `mcp/test/actions.test.ts` | The call action's typed values encoded exactly as the signature takes them, and values that do not fit refused; 1inch through `OneInchAdapterV2` with its `swap` call only, and Sushi no longer an action; addresses in the wrong letter case refused |
| `sdk/test/tenny.test.ts`, `mcp/test/tenny.test.ts` | Tenny's API through the SDK and through the server started with no vault settings: the status, reports and exposure map read, a day with no data refused, a vault check, a question answered; a bad Tenny URL leaving the Tenny tools out of setup mode |
| `mcp/test/quantum.test.ts` | The server as a co-signed quantum agent: created on first start, acting through its relayer inside its limits, a refused call spending no index, refusing to start without the key's record unless restoring, a restore numbered on chain, a relayer key that is not the co-signer or is a root key refused |

Policy vaults build and test from [`policy-vaults/`](policy-vaults#build-and-test): leanVM fetched at its commit with
the patch over it, `forge test` for the vault contracts and for the verifier on the real proof, `cargo test --release`
for the keystore program, and `e2e.py` for a vault's whole life on a local chain with real proofs.

Private AI credit builds and tests from [`private-credit/`](private-credit#running), with the same leanVM: the rules and
their proofs, and the server and the agent against the pool on a local chain.

## Components in detail

- `MortiseFactory`, `MortiseSetup`: a vault is a Safe 1.4.1 proxy (SafeL2) created through the
  canonical SafeProxyFactory at an address fixed by the root key and a salt, so anyone can pay for
  its creation and `createVault` returns the same vault if it already exists; `isVault` marks every vault
  it created or found at its address. During `Safe.setup`, `MortiseSetup` runs by delegatecall, refuses to
  run before Safe7579 exists, enables Safe7579 v2.0.0 as module and fallback handler, and
  installs the root validator and the Gate with no ERC-7484 registry. The Safe's only owner is a
  sealed address with no code and no key, so the Safe's own signature path never passes and the
  root validator is the one way in.
- `MortiseRootValidator`: the vault's root, one to ten keys with a threshold. Each key is an ECDSA
  address or a WebAuthn passkey verified on the P-256 curve through Solady's WebAuthn and the
  RIP-7212 precompile at `0x100`. It validates ERC-4337 user operations signed by enough distinct
  keys, accepts only Safe7579's `execute`, `installModule` and `uninstallModule` as their calls, and
  refuses every ERC-1271 message. Only the vault itself can replace its root, except
  through recovery: guardians the root names approve one exact new root, the change waits 7 to 90
  days, and the root can cancel it until then.
- `MortiseGate`: the vault's only executor and its policy engine. `execute` runs actions from an
  enabled agent; `trigger` runs what an enabled strategy module proposes (called by STATICCALL,
  told who triggered it, with its state kept in the Gate). For every action the Gate asks the adapter for a plan: the
  market, the calls and every token they can move. It checks the market and each call against the
  adapter's `rules()` and refuses any call to the vault, the Gate, Safe7579, the EntryPoint, an
  installed validator, executor, hook or pre-validation hook, a Safe module or the Safe guard. It
  reads the balances of the declared tokens, runs the calls as one batch through
  `executeFromExecutor`, reads them again, charges each decrease to the actor's limit for that token
  and period, checks the swap rate for swaps, and requires every ERC-20 approval and every approval on
  Uniswap's Permit2 in the batch to be back at zero. With open trading, an agent may also use markets
  the owner never listed and swap pairs the owner never priced; the limits and every rate the owner set
  still hold. Open markets on Uniswap v4, PancakeSwap Infinity or Morpho Blue reach every pool and market
  there, and the limits bound them. Agents act until a time the owner
  sets, and a pause freezes every agent and module of the vault. Settings are stored per vault and per
  install, so a vault that removes and reinstalls the Gate starts from empty settings.
- `MortiseTimelock`: an optional ERC-7579 hook that checks every root user operation. Tightening the
  Gate, scheduling, cancelling schedules, withdrawing ETH, tokens or positions (ERC-721) to the owner's
  registered addresses, removing the signer, sweeping a sub-vault, and a sub-vault call that only tightens
  its Gate or sends funds or positions back run at once. The hook reads a sub-vault call with the same decoder Safe7579 uses
  to run it. Anything else, such as a new agent, module or root, a change to the delay,
  the guardians or the registered addresses, cancelling a recovery or a transfer elsewhere, must be
  scheduled first and runs once, after the delay and before the schedule expires. It installs only
  in paymaster-only mode, since gas is paid before any hook runs. A stolen root key therefore cannot
  move funds out before the delay ends, while the owner can move everything to a registered address
  at once and clear the thief's schedules until the guardians replace the key.
- `MortiseGasTanks`: one gas tank per vault, for paymaster-only mode. A tank is a small paymaster that pays only
  its own vault's user operations, from its own EntryPoint deposit, so no vault's gas money sits with another's. It
  needs no stake and no signing server: while an operation is validated it touches only storage keyed by the vault,
  which ERC-7562 allows an unstaked paymaster, and the operation carries the current day, which the EntryPoint
  enforces as the operation's valid window. An operation costs at most a cap per operation, and the operations of
  one day at most a daily cap, both counted at each operation's maximum cost; the vault sets them, through the
  timelock when it has one. The tank's ETH leaves only to the vault or to an address registered in the vault's
  timelock. The withdrawal is named `transfer(address,uint256)` so that the timelock lets it through at once to a
  registered address, as it does a token transfer; a withdrawal to the vault itself waits for the timelock.
  A tank stops paying while it is frozen and while a recovery of the vault's quantum lock is pending. The vault's
  Gate pauser and any guardian of its root can freeze it at any time, and so can the vault, through the timelock
  when it has one; anyone can while the vault is paused at the Gate, which the vault can do at once, or while a
  quantum recovery is pending. Only the vault lifts a freeze, once the pause and any quantum recovery are over.
  A frozen tank still pays, within the caps, for the single calls that lead out of it: lifting the freeze or the
  pause, sending the tank's ETH to the vault or a registered address, scheduling or cancelling in the timelock,
  cancelling a recovery and replacing the guardians. `emptyTank` freezes the tank and sends all of it back
  to the vault without needing gas from it. The pauser and the guardians can call it at any time, and anyone can
  while the vault is paused at the Gate or a quantum recovery is pending, so an owner without either pauses the
  vault, which runs at once (paid by the tank, or by another sponsor if the day's cap is used up), and then empties
  the tank from any wallet. Anyone can refill a tank by sending it ETH, and an emptied tank's ETH only ever goes to the
  vault. The Gate's pause and the ECDSA root's recoveries are stored where a paymaster without stake may not
  read them, which is why they reach the tank through a freeze. A tank does not pay for an operation that creates
  its vault.
- `MortiseExitTanks`: one exit tank per vault, a second paymaster built like the gas tank (no stake, no signing
  server, no storage of its own, the day carried in the operation) that pays only the owner's way out. Every call
  of the operation must be one: ETH, a token or one of the vault's ERC-721s sent to an address registered in the
  vault's timelock; a call that tightens the vault (pausing it, switching an agent off, closing an adapter, market,
  open trading or module, unlinking, sweeping a sub-vault); a call that ends a pause or a pending recovery
  (unpausing, removing the pauser, lifting the gas tank's freeze, removing a watcher or the price bounds,
  cancelling the recovery, removing every guardian); cancelling schedules; or scheduling an operation made only of
  calls that end a pause or a recovery. The tank reads the calls exactly as Safe7579 decodes them, single or batch,
  so it judges the calls that run. The vault alone sets the caps per operation and per day and takes ETH out, and
  that ETH goes only to the vault; there is no pauser, guardian or freeze, so no one but the vault can stop the
  tank paying the owner's exit. The timelock's registered addresses are copied in by `syncDestination`, which
  anyone may call and which only copies what the timelock says, since a paymaster without stake cannot read them
  where the timelock keeps them.
- Families: a vault proposes a parent and the parent accepts it, one level deep. Either side can
  unlink, and a link ends when the parent removes the Gate, even if it installs it again later.
  `FamilyTransferAdapter` and the Gate's `ANY_FAMILY_VAULT` rule let tokens and ETH move only
  between linked vaults.
- `MortiseSubVaults`: creates sub-vaults and lets their parent run them. A sub-vault is a Safe 1.4.1
  with Safe7579, the Gate and this module, and no validator, at an address fixed by its parent and a
  salt; at creation it proposes its parent in the Gate. The parent installs the module too, so its own
  Gate refuses any agent call to it. `exec` runs a batch as the sub-vault and refuses any call to the
  sub-vault itself, to Safe7579 or to the module, so a sub-vault keeps exactly the modules it was created
  with. `sweep` moves the whole balance of each listed token and ETH back to the parent. Any contract can
  install the module and name a parent, so `isSubVault` marks the ones this contract created.
- `MortiseSigner`: optional ERC-1271 for the root, installed as a validator and as a static fallback that
  serves the vault's ERC-5267 domain (name "Mortise", version "1", the chain id and the vault's
  address). Messages are wrapped as ERC-7739 says, TypedDataSign or PersonalSign, so a signature names
  the vault it is for. It checks the root's keys and threshold in the root validator and never validates
  a user operation. It signs nothing while the vault has a hook: Safe7579 lets a signed message remove a
  hook after one day, which would cut the timelock short. Safe7579 sends an empty signature to Safe's own
  approved-hash check, so the ERC-7739 detection call does not reach the module; the Mortise SDK uses the
  format directly.
- `MortisePauseGuard`: a circuit breaker a vault can set as its pauser. The vault names watchers who may pause
  it at any time, and up to eight Chainlink price bounds: anyone can pause the vault once a fresh price leaves
  its bounds, while a stale or broken feed never does, so no one can freeze a vault because a feed went quiet.
  A pause freezes every agent and module, stop-loss tasks included, and only the root lifts it. With the
  timelock installed, unpausing and changing the guard wait for the delay, so the owner sends them together.
  Watchers and bounds are kept if the vault reinstalls the Gate.
- `MortiseQuantumLock`: the root validator of a quantum-locked vault, in place of `MortiseRootValidator`. It keeps
  the same root (one to ten ECDSA or passkey keys with a threshold), guardians, recovery and paymaster-only mode,
  and adds a hash-based key: HSS (RFC 8554, NIST SP 800-208) with two levels of `LMS_SHA256_M32_H10` and
  `LMOTS_SHA256_N32_W4`, so 2^20 one-time signatures of 5,076 bytes each, about 650,000 gas to verify. Every root
  user operation carries an HSS signature over its hash followed by the root's signature, and both must be valid.
  The HSS leaf index must be above every index the vault used before; validation records it, so a call that fails
  still spends its index and no one-time key signs twice on chain. The last 1,024 indices only sign a change of the
  vault's keys, or its scheduling when the timelock is on, so a key that runs out can always be replaced. A key the
  vault held once is refused forever, through rotation, reinstall or recovery. Root operations run plain calls only:
  no DELEGATECALL, no call back into the vault's own `execute` and no call to Safe7579 itself. The lock deploys the
  signer and the timelock that work with it, so it knows its own module set: the Gate, the sub-vault module as a
  parent only, that signer and that timelock. A root operation that calls the vault's own Safe or Safe7579 functions
  other than installing those modules or removing any module, or installs any other module, still runs, but marks
  the vault for good (`isTainted`), even if it then reverts: such an operation can leave a way in that no getter
  shows. Installing the sub-vault module as a child, or calling any module's onInstall or onUninstall directly,
  marks it too: the sub-vault module's parent could then make the vault call the lock. The one exception is the
  sub-vault module's or the timelock's onUninstall called directly right before installing that module in a batch
  that reverts as a whole: Safe7579 refuses to install a module twice, so the pair only runs when the module was not
  installed, and it clears what an agent left by calling the module's onInstall as the vault. Removing the lock
  marks the vault as well, and a vault without the lock is never reported locked anyway. The lock only takes a root
  from a vault that lists it as a validator, so a sub-vault's agent cannot give the sub-vault one. Guardians replace both keys at
  once: the new root they approve carries a new HSS key. ERC-1271 spends no one-time key: the lock's signer answers
  only for digests the vault approved on chain with `approveDigest` in a root operation, and every key change,
  uninstall or recovery voids them. Installed on a vault that already has a hook, the lock starts in paymaster-only
  mode. An existing vault moves to the lock in one root operation that installs it and uninstalls
  `MortiseRootValidator` and the old signer; every operation after that needs both signatures, and the check below
  reports locked the vaults created with the lock, whose whole history it can vouch for.
- `MortiseQuantumAgent`: an agent that signs with HSS instead of ECDSA, for owners who want the same protection on
  an agent. The owner enables the agent contract in the Gate like any agent. Each Gate call it forwards needs an HSS
  signature over the chain id, the agent's address, a deadline, the gas the Gate call gets, the relayer allowed to
  send it and the call, with the same index rule and rotation reserve as the lock. A call that runs spends its index
  even when the Gate refuses it, so its signature can never run again; a signed call that never ran stays valid
  until its deadline, as long as no higher index ran and the key was not rotated. Only the first 1 KB of a refusal's
  reason is kept, so recording it always fits in a transaction. The Gate gets exactly the signed gas: a sender that
  gives less makes the whole call revert, and nothing is spent. Naming a relayer keeps the choice of when the call
  runs with that relayer, which must be an account no one else can make call the agent: an EOA, or a contract with
  its own access control. A key rotation has no
  deadline or relayer, so it is signed only to be sent at once. `MortiseQuantumAgentFactory` creates one at an
  address fixed by its key. Agents that keep ECDSA keys stay bounded by their limits as before.
- `MortiseCosignedAgent`: a quantum agent that needs two keys for everything it does. Every call, key rotation and
  change of co-signer carries a valid HSS signature, with the parameters, index rule and rotation reserve of
  `MortiseQuantumAgent`, and must be sent by the co-signer, an account named at creation. Neither key alone acts,
  rotates the HSS key or replaces the co-signer, and only both together name a new co-signer, so the agent's server
  can move without a new agent or a root operation of the vault. A call is signed over the chain id, the agent's
  address, a deadline, the gas the Gate call gets, the co-signer and the call, so a signed call lapses when the
  co-signer changes. Each agent needs an HSS key no other agent holds. `MortiseCosignedAgentFactory` creates one at
  an address fixed by its co-signer, its key id and its key.
- `MortiseQuantumCheck`: `isLocked(vault)` tells, on chain, whether the vault's own command surface, its validators,
  modules and Safe layer, needs an HSS key now and has needed one since the vault was created. It says nothing about
  who holds that key: guardian recovery can replace it, and the answer is false while a guardian approval stands,
  but not after a recovery ran. The vault must be a genuine Safe 1.4.1 proxy on the Safe L2 singleton (code hash and
  singleton checked) with Safe7579 as its fallback handler, its only Safe owner the sealed address, its only Safe
  module Safe7579, its executors the Gate and the sub-vault module only, and no pre-validation hook. Then either it
  was created with the lock by the quantum factory, the lock never marked it, no parent commands it through the
  sub-vault module, its validators are the lock (initialized) and the lock's signer only, no guardian approval is
  pending, and every guardian is itself a locked vault with a root of its own (guardians may guard each other),
  never a sub-vault (a sub-vault's Gate does not refuse the lock as a target); or it is a sub-vault the sub-vault
  module created and its parent is locked.

  What the lock covers: every root operation and every ERC-1271 message of the vault, and through the check, its
  validators, modules and Safe layer. The Safe layer's sealed owner has no key at all; finding one for its address
  would take a search of about 2^80 steps even for a quantum computer. Verifying uses the SHA-256 precompile at
  `0x02`.
- `MortiseQuantumLockV2`: the root validator of a Lock v2 vault. It keeps every rule of `MortiseQuantumLock`
  (the root, guardians, recovery, paymaster-only mode, plain calls only, its own signer and timelock, the marks,
  and for HSS the index rule and the reserve of 1,024 indices) and lets the vault hold an HSS key, a key of a
  stateless scheme checked by a verifier contract, or both. Every root user operation carries a signature from each
  post-quantum key the vault holds, and the root's signature; SLH-DSA signs the operation's hash under the FIPS 205
  context `mortise/lock/v2/op`, so it keeps no index. The vault changes its keys in two steps. `proposeKeys`, in a
  root operation, names the new set with a proof from each new key, a signature over the vault, the chain, the lock,
  the keys and a nonce that moves on each time a proposal is applied or cancelled, under the context `mortise/lock/v2/possession` (a new HSS key proves with a leaf of its first tree
  and then signs only above it); a new proposal replaces a pending one. `executeKeys` applies it, called by anyone
  from 3 days after the proposal until 14 days after that; it voids every approved digest and ends a pending
  recovery, and a recovery ends a pending change. The vault cancels with `cancelKeys`, a guardian with
  `cancelKeysAsGuardian`. On a vault that holds an HSS key, that key can still rotate at once to another HSS key while no change is pending.
  A key the vault held once, HSS or stateless, is refused forever.
- `MortiseQuantumCheckV2`: `isLocked(vault)` for Lock v2 vaults, by every rule of `MortiseQuantumCheck` for vaults
  the Lock v2 factory created, plus one: every stateless verifier the vault uses, and the one a pending key change
  names, must have a runtime code hash the check approves: the deployed `SlhDsaVerifier`'s. A new
  scheme needs a new check, not a new lock. A guardian counts when this check reports it locked, or, when a first check
  is wired in, when that one does. The second deployed instance, which the SDK and the app read, has none wired in, so
  its guardians must be Lock v2 vaults.
- `SlhDsaVerifier`: verifies SLH-DSA signatures (FIPS 205) for the SHA2 parameter sets of security category 1. Its
  tweakable hashes go through the SHA-256 precompile, and it reads no storage, so a validator can call it while
  validating a user operation. The deployed instance runs SLH-DSA-SHA2-128s: 7,856-byte signatures and 32-byte
  public keys.
- `MortiseRestoreCounter`: numbers the restores of a post-quantum phrase on chain. The phrase gives a hash chain
  that ends at the anchor and holds 65,536 values to reveal, one per restore. Each restore reveals the next value
  down the chain: `numberRestore(anchor, value)` accepts a value only if its step hash is the chain's current tip
  (the anchor before the first restore), then counts the restore and makes the value the new tip. The step hash,
  `keccak256(abi.encode(STEP_TAG, chainid, counter, value))`, binds every chain to this counter on this chain.
  Anyone may send a value, since only the phrase produces it, so no ECDSA key is involved, and the contract has no
  admin.
- `MortiseAgentLease`: an agent for one ordinary key, the operator, that acts only while the owner keeps the lease
  alive. The vault names the lease, not the operator, as its agent or a module's keeper in the Gate, so the agent
  limits set there apply to what it executes; a module it triggers runs under the module's own limits. The owner
  renews it by revealing the next value of a hash chain whose anchor is fixed at deployment: each value adds the
  lease's step (1 hour to 7 days), never more than its lead (at least the step, at most 30 days) past now. When
  renewals stop, the operator stops, with no transaction needed. An optional kill value ends the lease for good, and
  so does the vault; `Gate.setAgent(lease, 0)` removes it as the agent at once, also under the timelock. Anyone may
  send a renewal or the kill value, which only does what the owner meant by revealing it. The hashes bind the
  factory, the Gate, the vault, the operator, the lease number, its step, its lead and its kill value, so a value
  revealed for one lease never renews a lease with other terms. The lease holds no funds and calls nothing but the
  Gate, for its own vault. `MortiseAgentLeaseFactory` creates one at an address fixed by its terms (vault, operator,
  number, step, lead, anchor and kill value), so the vault can name a lease in the Gate before it exists.
- `MortiseAgentLeaseV2`: the same lease from `MortiseAgentLeaseFactoryV2`, whose `trigger` also needs the Gate to
  name the lease as a live agent, so `Gate.setAgent(lease, 0)` stops both what it executes and the modules it
  triggers as their keeper, also under the timelock.
- `UniswapV4Adapter`: exact-input single-pool swaps through Universal Router 2.1.2 (`V4_SWAP` with
  `SWAP_EXACT_IN_SINGLE`, `SETTLE_ALL`, `TAKE_ALL`), so the output is paid to the vault. ERC-20
  input is approved to Permit2 and through Permit2 to the router for exactly the amount, both spent
  by the swap; ETH is sent as value, and whatever the pool does not take is swept back to the vault in
  the same call. The minimum output is never below the owner's swap rate. The market is the pool key,
  hook included.
- `MorphoBlueAdapter`: supply and withdraw of a Morpho Blue market's loan token, with the vault as
  position owner and receiver and no callback data. The market is the Morpho market id.
- `UniswapV3Adapter`: exact-input swaps through Universal Router 2.1.2 (`V3_SWAP_EXACT_IN`) on pools
  of the official Uniswap v3 factory, paid to the vault. ETH is wrapped in the router and any WETH a
  partial fill leaves is unwrapped back to the vault. The market is the pool address.
- `UniswapV4LiquidityAdapter`: opens, increases, decreases and closes Uniswap v4 positions through the
  official PositionManager. The vault owns every position and receives what it pays out, earned fees
  included. Every change needs the pool price inside the band set by the pair's two swap rates, and
  every approval is reset to zero in the same batch. The market is the pool id.
- `PonsV2Adapter` and `PonsV2Trader`: buys and sells on Pons V2 bonding curves, paid in ETH or the
  launch's pair token, for tokens the Pons V2 factory launched. The trader is a fixed entry point that
  looks up each token's curve, pays it and passes the output and any refund straight to the vault; it
  holds nothing between calls. The market is the curve.
- `FlapAdapter`: buys and sells through the Flap Portal, which routes to the bonding curve or the DEX
  after graduation and pays the vault. The
  market is the token pair.
- `UniswapV3LiquidityAdapter`: opens, increases, decreases, collects and burns Uniswap v3 positions through the
  official NonfungiblePositionManager. The vault owns every position and receives what it pays out. Opening,
  adding and taking liquidity need the pool price inside the band set by the pair's two swap rates, and every
  approval is reset to zero in the same batch. The market is the pool from the official factory.
- `Erc4626Adapter`: deposits into, withdraws from and redeems from a listed ERC-4626 vault, such as a Morpho
  vault. Shares are minted to the vault and assets come back to it; the approval is reset to zero.
- `TransferAdapter`: sends an ERC-20 from the vault to a recipient the owner listed for that token, for
  payroll, payments or a cold wallet. `WethAdapter` wraps and unwraps ETH.
- `AcrossAdapter`: bridges an ERC-20 through the Across SpokePool on a listed route. The output must be at
  least the route's rate, and the vault is the depositor, so under Across's rules only it can change a
  deposit and a deposit that expires is refunded to it. A deposit's quote time must be recent, so a bridge is prepared
  shortly before it runs.
- `UniswapV2Adapter`: exact-input swaps on one pair of the official Uniswap v2 factory through Universal
  Router 2.1.2 (`V2_SWAP_EXACT_IN`), paid to the vault. ETH is wrapped in the router and ETH output is
  unwrapped to the vault; an ERC-20 input is approved to Permit2 and through Permit2 to the router for exactly
  the amount, both spent by the swap. The minimum output is never below the owner's swap rate. The market is
  the pair address.
- `PancakeV3Adapter`: exact-input swaps on pools of the PancakeSwap v3 factory through the PancakeSwap
  Universal Router, paid to the vault, with ETH handled as in `UniswapV3Adapter`. PancakeSwap runs its own
  Permit2 on Robinhood Chain, so an ERC-20 input is approved to that Permit2 and through it to the router for
  exactly the amount; the ERC-20 approval must still end at zero, so that Permit2 can pull nothing after the
  batch. The minimum output is never below the owner's swap rate. The market is the pool address.
- `PancakeInfinityAdapter`: exact-input single-pool swaps on PancakeSwap Infinity CL pools through the
  PancakeSwap Universal Router (`INFI_SWAP` with `CL_SWAP_EXACT_IN_SINGLE`, `SETTLE_ALL`, `TAKE_ALL`), so the
  output is paid to the vault. ETH the pool does not take is swept back to the vault, and an ERC-20 input goes
  through PancakeSwap's Permit2 as in `PancakeV3Adapter`. The minimum output is never below the owner's swap
  rate. The market is the hash of the pool key, hooks included; only keys on the CL pool manager are accepted.
- `AeroSlipstreamAdapter`: exact-input single-pool swaps on Aero concentrated liquidity pools through the Aero
  SwapRouter, paid to the vault. The router wraps ETH and refunds what the pool does not take, and unwraps ETH
  output to the vault. An ERC-20 input is approved to the router for exactly the amount; for a WETH input any
  ETH left in the router goes to the vault first, so the router cannot pay the swap from it and leave the
  approval unspent. The minimum output is never below the owner's swap rate. The market is the pool address
  from the Aero CL factory.
- `OneInchAdapter`: swaps through the 1inch AggregationRouterV6 with calldata from the 1inch Swap API, `swap`
  and the `unoswap` family. It reads the calldata before anything runs: the output must go to the vault, the
  router must take exactly the declared amount, Permit2, partial fills and Uniswap v3 hops are refused, and
  the pair must have a swap rate in the Gate, even with an open floor. The route is chosen off-chain. The market is
  the token pair in its direction.
- `OneInchAdapterV2`: swaps through the same router with `swap` calldata only. There the router pays the output,
  at least the minimum the calldata names, from its own balance after the route runs, so the vault receives that
  minimum from the router itself, whatever else reaches it during the call. The other checks are those of
  `OneInchAdapter`: output to the vault, the exact amount, no Permit2 or partial fills, and a swap rate in the
  Gate that the minimum must reach. The market is the token pair in its direction.
- `SushiAdapter`: swaps through Sushi's RedSnwapper, the contract the Sushi Swap API routes through on
  Robinhood Chain, with calldata from that API. Only `snwap` is accepted, the output must go to the vault, the
  amount must be explicit, and the pair must have a swap rate in the Gate. The market is the token pair in its
  direction.
- `ListaLendingAdapter`: supply and withdraw of a Lista Lending (Moolah, a Morpho Blue fork) market's loan
  token, with the vault as position owner and receiver and no callback data. Markets with a supplier whitelist
  refuse the vault unless Lista listed it. The market id must be listed even with open markets, since a market
  can be created around an oracle of the creator's choosing.
- `AaveV3Adapter`: supply and withdraw on one Aave v3 pool fixed at deployment, Kaskad on Robinhood Chain. The
  vault holds the aToken and every withdrawal pays the vault, so the aToken is not a declared token and a
  withdrawal needs no limit. The market is the asset.
- `PriorsAdapter`: the Priors credit pool for ERC-8004 agents, from both sides. The vault lends USDG to the
  pool and takes it back, or borrows USDG on an agent identity it owns and repays it. Withdrawals and loans
  pay the vault, it repays only loans it took itself, and borrowing and repaying are refused while the
  identity has an active pool delegate other than the vault. Lending is one market and each identity is its
  own. Borrowing needs each identity listed, even with open markets.
- `BeefyAdapter`: deposits into and withdraws from a Beefy Cowcentrated Liquidity Manager (two tokens in, CLM
  shares out) and the Beefy vault that compounds CLM shares or any other want token. Shares and withdrawn
  tokens go to the vault, approvals are reset to zero after a deposit, and share tokens are declared, so
  withdrawals count against the limit on the shares. Each target must be listed even with open markets, since
  a fake vault would keep what it is approved.
- `PendleAdapter`: fixed yield on Pendle. It buys a market's PT with a token, sells it back before maturity
  and redeems it after, on markets of the official Pendle market factory only, with no aggregator swaps and no
  limit orders. The PT and the tokens go to the vault, approvals are exact, and every trade keeps the owner's
  swap rate. Each market must be listed even with open markets, since anyone can create one on the official
  factory around an SY of their own.
- `AeroLiquidityAdapter`: opens, adds to, takes from, collects and closes Aero concentrated liquidity
  positions through the Aero NonfungiblePositionManager, with the price band of the Uniswap liquidity adapters
  and every approval reset to zero in the same batch. The vault owns every position and receives what it pays
  out. The market is the pool from the Aero CL
  factory.
- `LighterAdapter`: USDG margin for Lighter perps, held in the vault's own Lighter account. Deposits credit
  the account of the vault's address, withdrawals land in the vault's pending balance on Robinhood Chain and
  claims pay the vault; the agent can also cancel every open order. Trading happens on Lighter with the account's API keys, which only the root can change. A deposit counts
  against the agent's USDG limit, which bounds what goes in per period.
- `LayerZeroOftAdapter`: sends one OFT, fixed at deployment (one adapter per OFT), through LayerZero on a
  route the owner listed: destination, recipient, the lowest amount received per amount sent and the highest
  messaging fee. The fee is paid in ETH from the vault and any excess is refunded to it; no compose message
  and no extra options. The token and ETH both count against the agent's limits.
- `CcipAdapter`: sends a token through Chainlink CCIP to an EVM recipient on a route the owner listed:
  destination chain, recipient, token and highest fee. Token only, no message; the fee is paid in ETH from the
  vault and the vault is the sender of record.
- `MorphoBorrowAdapter`: borrows on Morpho Blue against collateral the vault supplies, under a loan-to-value
  ceiling the owner sets per market, below the market's own LLTV. The vault is always the borrower and the
  receiver, and no callback data is passed. A borrow or a collateral withdrawal ends with a check of the
  position after it ran, interest included, so it is refused above the ceiling. The market is the Morpho
  market together with its ceiling and must be listed even with open markets. A listed ceiling serves every
  agent and module allowed the adapter. Borrowing is not charged to limits, since the ceiling and the
  collateral bound the debt; repaying is charged to the loan token's limit. The root can always repay and withdraw collateral directly.
- `Erc8004Adapter`: gives the vault an ERC-8004 agent identity on the IdentityRegistry. It registers one,
  owned by the vault and with the vault as its agent wallet, and updates its URI and metadata. It never
  transfers or approves the identity or points its agent wallet elsewhere, and the registry refuses the
  reserved agentWallet metadata key. An allowed agent can register more identities and update any identity the
  vault owns. No token moves.
- `X402Adapter` and `MortiseX402Escrow`: x402 payments from the vault. An x402 payment is an EIP-3009
  `transferWithAuthorization` signed by the payer, and an agent cannot sign for the vault, so the agent funds
  the escrow with exactly the payment and the escrow stands as the payer: through ERC-1271 it approves only
  the transfer it recorded, to that payee, for that amount, before its deadline. The server sees the escrow as
  the payer. After its deadline, at most a day away, anyone can send a payment no server collected back to the
  vault that funded it. Each payee must be listed even with open markets, and the payment counts against the
  USDG limit when it is funded.
- `X402PayerAdapter`: x402 payments to servers that take only a plain key as the payer. The agent signs the
  server's EIP-3009 `transferWithAuthorization` with a one-time key, and the vault sends that key exactly the
  signed value, which the server then collects. The vault sends nothing unless the authorization pays a payee
  the owner listed with a limit per payment (listed even with open markets), within that limit, with a window
  ending within a day, from a key with no code and no USDG that is neither the vault nor the payee, with a
  low-s signature and an unused nonce. Every payment counts against the agent's USDG limit, which bounds what
  its keys receive. A payment no server collects goes back to the vault when the agent signs it over with the
  same key.
- `MortiseCallAdapter` and `MortiseCallAdapterFactory`: let an agent call a fixed list of functions on other
  contracts, such as the keeper functions of a protocol whose admin rights the vault holds. The factory creates
  each instance at an address that follows from its whole configuration, so one factory serves every list. An
  instance holds up to 64 functions, each with its target, selector and exact number of argument words, limits
  on chosen words (equal, at most, at least, signed bounds, or the vault's own address), the most ETH per call
  and a minimum interval between two calls by one vault. The list never changes after creation. Each function
  is turned on per vault with the Gate's `setMarket`, and open markets turn none on. Common functions that
  move, approve or hand over assets, ownership, roles or upgrades, and common call wrappers, are refused at
  creation, so those stay on the vault's root path; whoever creates an instance decides which other
  functions and free arguments it allows, and `spec(i)` reads back what it allows. The tokens an instance
  watches, plus any the vault adds with `setVaultTokens`, are measured around each action and count against
  the agent's limits.
- `MortiseCallAdapterV2` and `MortiseCallAdapterFactoryV2`: the same call adapter with more checks at creation. The
  factory holds a list, fixed when it was deployed, of the Mortise contracts no instance may target: every contract
  then in `deployments/4663.json` except the factory itself, the buyback burner and the fee splitter, the last two
  left off so that a vault owning them can list keeper calls to them. An instance also refuses any contract that names
  its Gate as its `GATE`, such as an adapter or a lease, and any tank made by a listed tank factory. Signed bounds
  come as ranges, a lower and an upper bound on the same word, and 96 common functions that move or hand over
  assets, votes, ownership, roles, modules or upgrades, change another adapter's settings, or wrap other calls, are
  refused. A rule on the content of a dynamic argument binds only when its offset and length words are pinned with
  an equal rule. These checks hold for the instances the factory made, which its `isAdapter` tells.
- `AutomationModule`: up to eight tasks, each with up to four actions, run by the keeper the owner named for
  the task: once at a set time, on an interval a set number of times, or when a Chainlink price crosses a
  level. Amounts can be taken from the balance above a reserve, so one engine covers scheduled and recurring
  payments, price triggers, take-profit and stop-loss (tasks in one group cancel each other) and
  auto-compounding. Every amount counts against the balance and the module's limit left in the Gate, after
  what earlier actions of the same trigger spend: an amount taken from the balance is cut to fit, so a
  stop-loss larger than the limit sells up to the limit, and a fixed amount that does not fit waits. A broken
  or stale feed also means the task waits. One trigger runs all of a keeper's due tasks together and fails as
  a whole if one action fails, so a task that must never be held up, such as a stop-loss, gets its own
  keeper. The keeper chooses when a due task runs; swap prices stay bounded by the vault's swap rates.
  Changing the tasks replaces all of them, and under the timelock the new list is the one written when the
  change was scheduled: after a task runs, the change is scheduled again, or the module is disabled, at once,
  while the change waits.
- `RebalanceModule`: keeps two tokens near a target share of their combined Chainlink value. When a share
  leaves its band, the module sells the excess through the swap the owner prepared, cut to the balance and
  the module's limit, with a minimum output set from the oracle value less the owner's slippage. A sale that
  cannot reach that minimum fails its keeper's trigger, so a pair that must not hold others up gets its own
  keeper.
- `CompoundModule`: puts the fees of the vault's liquidity positions back into them, up to eight positions,
  each on its own schedule and keeper. A position earns two tokens and its deposit takes both amounts at once,
  so each round takes two triggers: the first collects the fees and notes the vault's balances, the second,
  within an hour, deposits what each balance rose by, cut to the module's limits. Both amounts must reach the
  owner's least amounts, which cannot be zero and should be large enough to add liquidity, or the round ends
  without a deposit and the fees stay in the vault. A deposit that still fails holds up the keeper's other
  positions until the hour passes, so a position that must not wait gets its own keeper.
- `DcaModule`: the same swap at a fixed interval, a set number of times, through any swap adapter.
  Every plan names a keeper, and only the keeper triggers it, so no one else can move the pool price and
  run the swap in the same transaction. A late trigger never lets missed runs pile up.
- `MortiseDepositRouter`: deposits of ETH or any ERC-20 straight from the sender to a vault, with a fee
  in the deposited token (at most 50 bps; a raise waits 7 days and lapses 7 days later, lowering is
  immediate) paid straight to the fee recipient. While a limit is set, it counts the USD value each
  vault receives through it by Chainlink feeds: ETH, USDG and 35 Robinhood stock tokens. Tokens without
  a feed are accepted and not counted, so no one can fill another vault's limit with a token priced in a
  pool they made. Feeds are fixed at deployment; the owner can only remove one that stops working. The
  router holds no funds.
- `MortiseFeeSplitter` and `MortiseBuybackBurner`: where the deposit fees go. The router pays its fees to the
  splitter, which sends 70% of its ETH to the burner and 30% to a born-locked research vault; both destinations
  are fixed at deployment, and anyone can trigger the split. The owner swaps other fee tokens to ETH inside the
  splitter only: at no less than 97% of their Chainlink value when the router prices them, otherwise only in the
  token's Pons pool at or above the owner's minimum. MORTISE fees are never sold; they are burned. The owner runs
  the buyback with an amount and a minimum: the burner buys MORTISE in its Pons pool and burns everything it holds
  in the same transaction.
- `BellwetherLadder`: the 20 rungs of arXiv 2508.14011, generated with their points into `BellwetherCurves` and
  checked at deployment: both points on the curve and n times the base point at infinity. A rung's answer is the k
  with k * P = Q, checked by `BellwetherCheck` in Jacobian coordinates without inversion. Answers go through commit
  and reveal; a correct reveal makes the rung fall, and for one day after it a reveal of an earlier commitment to
  the same k takes the rung. After that day anyone can pay the reward to the winner's recipient. The reward is the
  rung's share of the pot, capped at 144 and 160 bits by a USD amount priced through the Chainlink ETH/USD feed,
  which must be no older than 26 hours. A speed test reads the L2 block hash through ArbSys, since `block.number`
  on Robinhood Chain is an L1 estimate; it is sealed while that hash is still readable, within 256 blocks, and its
  commitments must come after the seal. A reward its recipient refuses, or cannot take within a 100,000 gas
  stipend, is recorded as owed, kept out of the pot, and anyone can push it later with all the gas it needs.
- `BellwetherGuard`: a watcher of `MortisePauseGuard` for the Bellwether signal. A vault joins from its root by
  making `MortisePauseGuard` its pauser, naming the guard a watcher there and choosing level 1 or 2. `trigger`
  pauses it once the signal reaches that level and has risen since its last pause; anyone can call it, and its only
  outside calls are the ladder's `signal()` and `MortisePauseGuard.pause`.
- `CreatorFeeSplitter`: built as the creator fee recipient of one Pons launch, MORTISE. It accepts ETH only from the Pons fee
  escrow; `distribute` claims its whole credit and splits only what that claim brought, 10% to the ladder rounded
  down and the rest to the launch wallet. Tokens the escrow credits go whole to the launch wallet. Through the
  splitter, only the launch wallet can hand the recipient role on, 30 days after announcing it, and it can cancel
  the move until then; ETH the escrow already credited the splitter is still split.
- `MortiseVoterRewards`: the Mortise Bench voter reward. `run()`, open to anyone, calls the splitter's `distribute`,
  adds a tenth of what it claimed to the shortfall and covers as much of it as the reserve holds; only the launch
  wallet funds or withdraws the reserve. The operator posts a round with a Merkle root and its total weight, taking the whole pot; for one day
  the launch wallet can veto it. Then `pay` sends each proven voter its amount times weight over total, with a
  100,000 gas stipend; a voter whose transfer fails is owed and calls `release` or `releaseTo`. A round never pays
  more than its amount, and after 30 days `expire` returns what is unpaid to the pot.

## Security

- 9 Certora rules on the Gate and 131 Halmos symbolic properties across the contracts pass on this code. The
  contracts are also tested on a fork of Robinhood Chain mainnet against the real protocols they reach, a red
  team suite of attacks and fuzz tests included, and the deployment test finds every contract the deployment script made at the address its
  current code gives, by CREATE2 or through the quantum lock that creates it, so its code is unchanged.
- The policy vaults' verifier runs the checks the patched leanVM records from its Rust verifier, and its tests hold it to that
  code: 94 runs with one input word changed and 84 changed rows, each refused where the Rust code refuses, and 45
  programs of single ops against the Rust code's own run.
- Every Mortise contract is immutable and verified on Sourcify, so the code anyone reads here is the code that
  runs.
- To report a vulnerability, open a [private security advisory](https://github.com/mortiseagentvault/mortise/security/advisories/new)
  on this repository rather than a public issue.

The full security model is in the [docs](https://docs.mortiseagentvault.xyz/reference/security).

## License

[MIT](LICENSE), except `lib/`, which keeps the licenses of its dependencies.
