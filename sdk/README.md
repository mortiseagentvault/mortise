# Mortise SDK

TypeScript client for [Mortise](../README.md) vaults on Robinhood Chain (chain id 4663). It builds on
[viem](https://viem.sh) and covers both sides of a vault:

- **Owner side.** Root userOps for ERC-4337 EntryPoint v0.7: vault creation, Gate settings, the timelock,
  sub-vaults, recovery and gas-sponsor mode, signed by one key, several keys or a passkey.
- **Agent side.** Actions for every adapter, simulation, execution through the Gate, module triggers and a
  read of what an agent may still do.
- **Post-quantum.** Vaults under the quantum lock, whose root operations need the owner's keys and a
  hash-based HSS signature (RFC 8554, NIST SP 800-208), and quantum agents signed by an HSS key alone. The
  SDK signs HSS itself and keeps every one-time key used once.
- **Gas tanks.** A vault's own paymaster: the vault's root operations paid from ETH set aside for gas, within
  caps per operation and per day.

The addresses of the deployed contracts are built in; see [`deployments/4663.json`](../deployments/4663.json).

## Install

```sh
npm install @mortiseagentvault/sdk viem
```

Requires Node.js 20 or later. The package is a single bundled module with no runtime dependencies: it
carries the parts of viem it uses, and its types expect the viem clients you create yourself. The
licenses of the bundled code are in `dist/THIRD_PARTY_NOTICES.txt`.

viem itself pins `ws` 8.21.0, which `npm audit` reports
([GHSA-37g9-w4hg-h9qr](https://github.com/advisories/GHSA-37g9-w4hg-h9qr)); `ws` is only loaded by viem's
WebSocket transport. The SDK's bundle contains no `ws` code; your project loads `ws` only if you create a
viem WebSocket client yourself. To move your project to the patched release, add this to its `package.json`:

```json
"overrides": { "ws": "^8.23.1" }
```

## Owner: create a vault and add an agent

The first root userOp deploys the vault and configures it in one step.

```ts
import { createPublicClient, createWalletClient, http, parseEther } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import {
  ETH, robinhood, mortise, markets, gate, singleKeyRoot, ecdsaRootSigner,
  predictVault, buildRootOp, sendUserOpToBundler,
} from "@mortiseagentvault/sdk";

const client = createPublicClient({ chain: robinhood, transport: http(RPC_URL) });
const owner = privateKeyToAccount(OWNER_KEY);
const root = singleKeyRoot(owner.address);
const vault = await predictVault(client, root, 0n);
// Fund `vault` with ETH for gas (or use a paymaster), then:

const day = 86_400n;
const until = (await client.getBlock()).timestamp + 30n * day;
const op = await buildRootOp(
  client,
  vault,
  {
    kind: "execute",
    calls: [
      gate.setAgent(AGENT, until),
      gate.setAdapterAccess(AGENT, mortise.weth, true),
      gate.setMarket(mortise.weth, markets.weth(), true),
      gate.setCap(AGENT, ETH, parseEther("0.1"), day),
    ],
  },
  { root, signers: [ecdsaRootSigner(0, owner)], create: { salt: 0n }, bundlerUrl: BUNDLER_URL },
);
const result = await sendUserOpToBundler(client, BUNDLER_URL, op);
```

A root of several keys is `{ members: [...], threshold }`. Each signer passes its index in the root, and
`encodeRootSignature` orders the signatures as the root validator expects. Passkey members sign WebAuthn
assertions; `encodePasskeySignature` packs one and normalises `s` to the low half of the curve order.

Guardians set with `root.setGuardians` can replace a lost root: each one calls `approveRecovery` from its own
key, and once the threshold approves and the delay has passed, anyone calls `executeRecovery`. The root can
cancel a pending recovery with `root.cancelRecovery` until then.

## Agent: act inside the limits

The agent uses its own key, sends transactions to the Gate and pays its own gas. It never holds the
vault's funds or its root keys.

```ts
import { actions, simulateActions, executeActions, permissions, mortiseErrorName } from "@mortiseagentvault/sdk";

const wrap = [actions.weth({ wrap: true, amount: parseEther("0.01") })];
try {
  await simulateActions(client, agent.address, vault, wrap);
} catch (err) {
  console.log(mortiseErrorName(err)); // e.g. "CapExceeded", "MarketNotAllowed", "NotAgent"
}
const receipt = await executeActions(client, agentWallet, vault, wrap);
const p = await permissions(client, vault, agent.address, { adapters: [mortise.weth], tokens: [ETH] });
```

`actions.*` encodes the input of each adapter, in exactly the layout its `plan()` decodes, and `markets.*`
gives the market id the owner allows for it:

| Kind | Adapters |
|---|---|
| Swaps | Uniswap v2, v3 and v4, PancakeSwap v3 and Infinity, Aero Slipstream, 1inch, Sushi, Pons, Flap |
| Liquidity | Uniswap v3 and v4 positions, Aero CL positions, Beefy CLM and vaults |
| Lending and yield | Morpho Blue (supply, and borrowing under a listed loan-to-value ceiling), Aave v3, Lista Lending, ERC-4626, Pendle PT, the Priors credit pool |
| Bridges | Across, LayerZero (USDG OFT), Chainlink CCIP |
| Payments and identity | x402 through `MortiseX402Escrow`, the vault's ERC-8004 identity |
| Venues and moves | Lighter perps margin, WETH, listed transfers, family transfers |

1inch and Sushi take the router calldata from their own swap APIs: the adapters check it (output to the
vault, the exact amount, a floor on the pair) before the vault signs anything.

## x402 payments

The vault pays x402 resources through `MortiseX402Escrow`, which stands as the EIP-3009 payer and approves
exactly one payment per funding (ERC-1271). The owner lists each payee; the agent then pays it:

```ts
import { gate, markets, mortise, payX402 } from "@mortiseagentvault/sdk";

// Owner, once per seller: gate.setMarket(mortise.x402, markets.x402Payee(PAYEE), true)
const paid = await payX402(client, agentWallet, vault, "https://seller.example/resource", { maxValue: 100_000n });
console.log(paid.status, paid.collected, paid.settlement);
```

`payX402` reads the 402 answer (v2 header or v1 body), funds one payment in USDG, and asks again with it.
The seller's facilitator must accept a contract payer, as the official `@x402/evm` facilitator does. A
payment the seller never collects goes back to the vault after its deadline with `x402Escrow.reclaim(nonce)`,
which anyone may send. A failure after the payment's terms are fixed throws an `X402PaymentError` whose
`terms.nonce` is the one to reclaim, so a funded payment is never lost track of.

## Circuit breaker and auto-compound

`pauseGuard.*` makes `MortisePauseGuard` the vault's pauser (`gate.setPauser(mortise.pauseGuard)`), names
watchers that may pause at any time, and sets Chainlink price bounds that let anyone pause once a fresh price
leaves them. Unpausing stays with the root.

`moduleState.compound` builds the state of `CompoundModule`, which puts a position's fees back into it in two
triggers: collect, then deposit what the balances rose by. The deposit is an `increase` action with zero
amounts; `compoundWords.increase` names the words the module fills.

## Quantum-locked vaults

A locked vault's root operations carry two signatures: its keys (ECDSA signers or passkeys) and an HSS
signature (two levels of LMS_SHA256_M32_H10 with LMOTS_SHA256_N32_W4, 2^20 one-time keys). A quantum computer
that breaks the first still cannot forge the second.

The HSS key comes from a new 24-word backup phrase, never a wallet's own. One phrase holds many keys, by
number: one per contract and one per rotation.

```ts
import {
  generateQuantumPhrase, hssKeyFromPhrase, HssSigner, singleKeyRoot, ecdsaRootSigner,
  createLockedVault, buildLockedRootOp, initIndex, funds, sendUserOpToBundler, restoreCounterKey,
  restoreGeneration,
} from "@mortiseagentvault/sdk";
import { privateKeyToAccount } from "viem/accounts";
import { fileIndexStore } from "@mortiseagentvault/sdk/node";

const phrase = generateQuantumPhrase(); // write it down; it is the only backup of the HSS key
const hss = new HssSigner(hssKeyFromPhrase(phrase, 0));
const lockRoot = { root: singleKeyRoot(owner.address), ...hss.publicKey() };
const vault = await createLockedVault(client, wallet, lockRoot, 0n);
const store = fileIndexStore(STATE_DIR, hss.publicKey().quantumId);
const counter = privateKeyToAccount(restoreCounterKey(phrase)).address;
await initIndex(store, { contract: vault, generation: await restoreGeneration(client, counter) });

const op = await buildLockedRootOp(client, vault, { kind: "execute", calls: [funds.sendEth(TO, AMOUNT)] }, {
  root: lockRoot.root, signers: [ecdsaRootSigner(0, owner)], hss: { signer: hss, store, counter }, bundlerUrl: BUNDLER_URL,
});
await sendUserOpToBundler(client, BUNDLER_URL, op);
```

An HSS one-time key that signs two different messages can be forged, so the SDK never lets that happen:

- every index is written to the store, flushed to disk, before the signature exists;
- the index is never below the one the contract will accept next, and a signer never runs more than 64
  indices ahead of it;
- everything that can refuse the operation (the lock's own rules, the simulation, a paymaster's checks or
  the vault's own funds) runs before an index is taken, so a refused operation costs none;
- one key signs for one contract: a key any other contract ever held is refused;
- the user operation hash both keys sign is computed locally, never taken from the RPC.

The store must stay on the machine that signs: never back it up, sync it or copy it. On a new machine the phrase
is restored with `numberRestore`, which sends one small transaction from the phrase's own restore counter
(`restoreCounterKey`; `restoreFunding` gives the ETH it needs and `checkRestore` what would refuse the restore
before it is numbered), then `restoreIndex`, with the contract's next index read in the block that numbered the
restore (`numberRestoreAt` gives that block), which starts the new store past anything signed elsewhere. Each
record keeps the counter's nonce from when it started; pass the counter's address (`hss.counter`, or `counter`
in a quantum agent's key) and a record stops signing once the phrase was restored anywhere after it, so only the
latest restore signs and two devices never reach the same index. The SDK reads the counter and the contract's
next index at one block, so a node behind the others cannot mix old and new state. Start a new key's record with
`initIndex(store, { contract, generation })`, the generation being `restoreGeneration(client, counter)`. This
follows RFC 10033 on the state and backup of hash-based signatures.

The SDK also refuses to sign a root call the lock would refuse or that would mark the vault tainted for
good (`reviewLockCall`). `lock.*` holds the lock's settings, `quantumTimelock.*` its timelock, `lock.setQuantumKey`
rotates the HSS key (it may use the key's last indices, which only a rotation may), and `migrateToLock` moves
an ECDSA vault under the lock in one root operation of its old root. `vaultStatus` reports a vault's kind,
its HSS key and how many signatures it has left; QuantumCheck calls locked only the vaults born locked.

## Gas tanks

A gas tank is the vault's own paymaster, holding ETH for its gas apart from its funds. It pays only that
vault's root operations, within a cap per operation and a cap per UTC day that the vault sets, and it is how a
timelocked vault, which must name a paymaster, pays its gas.

```ts
import { createTank, fillTank, tank, tankPaymaster, tankStatus, wayBack } from "@mortiseagentvault/sdk";

await createTank(client, wallet, vault); // anyone may
// root call: tank.setLimits(parseEther("0.0005"), parseEther("0.002"))
await fillTank(client, wallet, vault, parseEther("0.001"));
const op = await buildLockedRootOp(client, vault, call, { ...options, paymaster: tankPaymaster(client, vault) });
```

`tankPaymaster` refuses before signing what the tank would refuse: a frozen tank, a pending quantum recovery,
a maximum cost over either cap or over the tank's ETH, or an operation signed in the last five minutes of the
UTC day. A guardian or the Gate pauser can `freezeTank` or `emptyTank` (which sends all of it back to the
vault) at any time. A frozen tank still pays the way back, single calls built with `wayBack`: unfreeze,
unpause, the tank's own transfer, timelock schedules, cancelRecovery and setGuardians. An emptied tank is
refilled with a plain transfer (`fillTank`).

## Quantum agents

A quantum agent is a `MortiseQuantumAgent` contract whose only key is an HSS key. The vault names its address
in the Gate like any agent; the Gate applies every limit. A relayer account sends its calls and pays their gas,
and is named in each signature, so no one else can send them.

```ts
import { createQuantumAgent, predictQuantumAgent, sendAsQuantumAgent, quantumActReceipt, actions } from "@mortiseagentvault/sdk";

const key = new HssSigner(hssKeyFromPhrase(agentPhrase, 0));
const agent = await predictQuantumAgent(client, key.publicKey()); // owner: gate.setAgent(agent, until), adapters, caps
await createQuantumAgent(client, relayer, key.publicKey()); // { agent, created }
const hash = await sendAsQuantumAgent(client, relayer, agent, { signer: key, store }, {
  kind: "execute", vault, actions: [actions.weth({ wrap: true, amount: parseEther("0.01") })],
});
const receipt = await quantumActReceipt(client, agent, hash);
```

The Gate call is simulated as the agent before it is signed, so a call the Gate would refuse spends no index.

## Errors

Contract errors decode by name with `mortiseErrorName` and `decodeMortiseError`. Safe7579 reports a
failing hook, or a failing call inside a batch, as a bare `ExecutionFailed`. `simulateRootCall` then
recovers the reason itself and throws a `RootCallError` that names the source: the vault's hook (for
example the timelock's `NotScheduled`), the index of the failing call in the batch, or the module that
refused to install.

## Tests

The tests run against the live Mortise contracts on a local fork of Robinhood Chain mainnet. Nothing is
mocked. They need Node.js 22.6 or later and [Foundry](https://book.getfoundry.sh)'s `anvil` on the `PATH`.

The tests import the built package, so build it first:

```sh
npm install
npm run build
npm test                     # forks the public RPC
FORK_RPC=<url> npm test      # or a private RPC
```

## License

MIT
