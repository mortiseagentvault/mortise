# Mortise SDK

TypeScript client for [Mortise](../README.md) vaults on Robinhood Chain (chain id 4663). It builds on
[viem](https://viem.sh) and covers both sides of a vault:

- **Owner side.** Root userOps for ERC-4337 EntryPoint v0.7: vault creation, Gate settings, the timelock,
  sub-vaults, recovery and gas-sponsor mode, signed by one key, several keys or a passkey.
- **Agent side.** Actions for every adapter, simulation, execution through the Gate, module triggers and a
  read of what an agent may still do.
- **Post-quantum.** Vaults under the quantum lock, whose root operations need the owner's keys and a
  hash-based HSS signature (RFC 8554, NIST SP 800-208), and quantum agents that need an HSS key and a co-signer.
  The SDK signs HSS itself and keeps every one-time key used once.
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
  ETH, robinhood, mortise, markets, gate, agentCalls, singleKeyRoot, ecdsaRootSigner,
  predictVault, buildRootOp, sendUserOpToBundler,
} from "@mortiseagentvault/sdk";

const client = createPublicClient({ chain: robinhood, transport: http(RPC_URL) });
const owner = privateKeyToAccount(OWNER_KEY);
const root = singleKeyRoot(owner.address);
const vault = await predictVault(client, root, 0n);
// Fund `vault` with ETH for gas (or use a paymaster), then:

const day = 86_400n;
// The agent named for 30 days (DEFAULT_AGENT_DAYS) unless `until` says otherwise, with its adapters and caps.
const agent = await agentCalls(client, AGENT, { adapters: [mortise.weth], caps: [{ token: ETH, limit: parseEther("0.1"), period: day }] });
const op = await buildRootOp(
  client,
  vault,
  { kind: "execute", calls: [...agent, gate.setMarket(mortise.weth, markets.weth(), true)] },
  { root, signers: [ecdsaRootSigner(0, owner)], create: { salt: 0n }, bundlerUrl: BUNDLER_URL },
);
const result = await sendUserOpToBundler(client, BUNDLER_URL, op);
```

`agentCalls` keeps an ECDSA agent (an ordinary key, or an agent lease) to the markets and price floors the owner
lists and leaves the ERC-8004 identity adapter to quantum agents and the root. `gate.*` sets anything else, and
`NEVER` as `until` names an agent with no end.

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
| Swaps | Uniswap v2, v3 and v4, PancakeSwap v3 and Infinity, Aero Slipstream, 1inch, Pons, Flap |
| Liquidity | Uniswap v3 and v4 positions, Aero CL positions, Beefy CLM and vaults |
| Lending and yield | Morpho Blue (supply, and borrowing under a listed loan-to-value ceiling), Aave v3, Lista Lending, ERC-4626, Pendle PT, the Priors credit pool |
| Bridges | Across, LayerZero (USDG OFT), Chainlink CCIP |
| Payments and identity | x402 through `MortiseX402Escrow` or a one-time payer key, the vault's ERC-8004 identity |
| Venues and moves | Lighter perps margin, WETH, listed transfers, family transfers |

1inch takes the router's `swap` call from 1inch's swap API, through `OneInchAdapterV2`: the adapter checks it
(output to the vault, the exact amount, a floor on the pair) before the vault signs anything, and the router pays
the vault at least the call's minimum from its own balance. Gate access and markets belong to one adapter, so a
vault set up for the first 1inch adapter (`retiredAdapters.oneInch`) gives `OneInchAdapterV2` access and lists its
pairs again before `actions.oneInch` runs, and takes the first adapter's access away (`retiredAccess` below).

## Agent leases

An agent lease (`MortiseAgentLeaseV2`) is an agent for one ordinary key, its operator, that acts only while the
owner keeps the lease alive. The vault names the lease in its Gate, so the agent limits set there apply to what it
executes; a module it triggers as keeper runs under the module's own limits. The owner
renews it by revealing the next values of a hash chain only the owner's secret produces: each value adds one
step (1 hour to 7 days), never further than `maxAhead` (up to 30 days) from now. When renewals stop, the lease
stops the operator by itself; nothing needs to be sent to revoke it.

```ts
import {
  generateLeaseSecret, leaseChainFor, nextLeaseNumber, leaseSetup, leaseLinks, renewLease, leaseStatus,
  executeActions, actions, gate, mortise, ETH,
} from "@mortiseagentvault/sdk";

const secret = generateLeaseSecret(); // or leaseSecretFromPhrase(phrase); keep it like a private key
const number = await nextLeaseNumber(client, vault, operator.address);
const chain = await leaseChainFor(client, secret, { vault, operator: operator.address, number, step: 3600n, maxAhead: 86_400n, kill: true });
const { lease, calls } = await leaseSetup(client, chain, GATE_UNTIL);
// The vault's root operation: create and name the lease, then its adapters and caps, as for any agent.
const ownerCalls = [...calls, gate.setAdapterAccess(lease, mortise.weth, true), gate.setCap(lease, ETH, CAP, 86_400n)];

// Renewing: read the values and send them at once. They are all a renewal needs, so the owner keeps them until
// they are sent.
await renewLease(client, ownerWallet, lease, await leaseLinks(client, lease, chain, 24));

// The operator acts through the lease; its errors (LeaseExpired, NotOperator) come with the Gate's.
await executeActions(client, operatorWallet, vault, [actions.weth({ wrap: true, amount })], { lease });
const s = await leaseStatus(client, lease, chain); // version, leaseUntil, live, named, canAct, renewalsLeft
```

Each lease's chain and kill value come from the secret and every one of its terms, so a value revealed for one
lease never renews another. `killLease` ends a lease at once with its kill value, from any account;
`leaseEnd(lease)` is the vault's own call, and `gate.setAgent(lease, 0n)` stops it at once, both what it
executes and, for a `MortiseAgentLeaseV2`, the modules it triggers. For a lease of the first factory (`version` 1)
or any other agent, `agentCutOff` below gives every call that cuts it off. A
chain lasts two years of steps; then the owner makes a lease with the next number. `nextLeaseNumber` gives the
lowest number no lease of the vault and operator uses, and `leaseSetup` refuses a number another lease holds while
the Gate names it, and a lease that has ended. Keep the chain object as `leaseChain` returns it: its kill value is
not copied by spreading or cloning it.

## Agent requests

An agent with a wallet key asks its owner for a vault, or for more room in one, with a link to the Mortise app
signed by its key (EIP-191 over the request's canonical JSON). The app checks the signature and shows the owner
every address and amount before the wallet signs. A link expires after 7 days (`REQUEST_MAX_AGE`).

```ts
import { requestSecret, signRequest, requestLink, readRequest, findRequestVaults, mortise, ETH } from "@mortiseagentvault/sdk";

const secret = requestSecret(); // keep it with the agent: it is how the agent finds its vault
const issuedAt = Math.floor(Date.now() / 1000);
const link = requestLink(await signRequest(agent, {
  v: 1, kind: "vault", chainId: 4663, agent: agent.address, issuedAt,
  lease: { step: 86_400, ahead: 604_800, secret },
  owner: OWNER_WALLET, // the agent then takes only a vault whose root is this wallet alone
  plug: { adapter: mortise.weth, cap: { token: "ETH", amount: "0.05", days: 1 } },
  bellwether: 2, signer: false, note: "Wraps ETH for its jobs",
}));

// Once the owner made the vault from the link:
const [found] = await findRequestVaults(client, agent.address, [{ secret, issuedAt, owner: OWNER_WALLET }]);
// found.vault, found.lease: the agent acts through the lease.

// The app's side: who signed, after every check.
const { request, signer } = await readRequest(new URL(link).hash, Math.floor(Date.now() / 1000));
```

The lease the app makes for a vault request takes the number `requestLeaseNumber(secret, vault)`, so
`findRequestVaults` takes only a lease made from this request: for the agent's key, inside the request's window,
named by the vault's Gate and not ended, in a vault a Mortise factory made. A change request (`kind: "change"`)
asks for up to 4 adapters with their markets, caps and price floors in a vault that names the agent. Tokens are
written as `"ETH"` or an address, amounts in whole units. `requestPlugCalls` turns a request's adapter into the
Gate calls the app makes for it, the same calls call for call, with `requestCapCall`, `requestFloorCall` and
`removeCapCall` for single settings.

## Call adapters

A call adapter (`MortiseCallAdapterV2`, made by `MortiseCallAdapterFactoryV2`) lets an agent call a fixed list of functions on other contracts, for
example a protocol's keeper functions. Each listed function has a target, a selector, a number of 32-byte
argument words, the most ETH per call, the shortest time between two calls and rules on its arguments (equal,
at most, at least, signed bounds, or the vault's own address). The list never changes once the factory makes the
adapter; the vault turns each function on as a market, and the tokens in `watched` are measured around every
action so their outflow counts against the agent's caps. Common functions that move, approve or hand over
assets, votes, ownership, roles or upgrades, and common call wrappers, are refused when the adapter is made
(`CALL_ADAPTER_REFUSED`), and so are Mortise's own contracts and the instances its factories make for a vault. That
list is a safety net, not a proof: the owner who lists a function decides that its free arguments cannot hurt the
vault or the contract it administers.

```ts
import {
  callSpec, checkCallSpecs, predictCallAdapter, createCallAdapter, callAdapterSetup, callAdapterInfo,
  callAdaptersOf, callStepFor, actions, executeActions, gate, ETH,
} from "@mortiseagentvault/sdk";

const specs = [
  callSpec({ target: PROTOCOL, signature: "report(uint256)", minInterval: 3600, rules: [{ arg: 0, check: "AtMost", value: 100_000n }] }),
];
checkCallSpecs(specs, []); // the adapter's creation checks that need no chain reads, before anything is sent
const adapter = await predictCallAdapter(client, specs, []);
// The vault's root operation: make the adapter, name the agent, give it access, turn function 0 on and cap ETH.
const ownerCalls = [
  createCallAdapter(specs, []),
  gate.setAgent(agent.address, AGENT_UNTIL),
  ...callAdapterSetup({ actor: agent.address, adapter, specs, enable: [0], caps: [{ token: ETH, limit: CAP, period: 86_400n }] }),
];

// The agent finds its adapters and reads the list from the chain, then builds each step against it.
const [found] = await callAdaptersOf(client, vault, agent.address);
const info = await callAdapterInfo(client, found, vault); // functions, enabled, lastCall, readyAt
const step = callStepFor(info.functions[0], { signature: "report(uint256)", values: [42_000n] });
await executeActions(client, agentWallet, vault, [actions.call(found, [step])]);
```

A function with a dynamic argument (bytes, string, or an array of fixed-size values) takes `shape`, sample values
with the lengths every call will use. `callSpec` then fixes the call's length and pins each dynamic argument's
offset and length words with `Equal`, so a rule on its content binds; such a rule names its word:

```ts
callSpec({ target: PROTOCOL, signature: "setRoute(address[])", shape: [[TOKEN_A, TOKEN_B]], rules: [{ word: 2, check: "Equal", value: TOKEN_A }] });
```

A list given as raw words is checked word by word only: its author pins each dynamic argument's offset and length
word with an `Equal` rule, since `checkCallSpecs` cannot tell a raw word from an offset. `callAdapterInfo` and `callAdaptersOf` read adapters of
either factory; `version` tells which one made it.

From 1.3.0 every root operation is checked before it is signed (`assertSafeGrants`), scheduled calls and sub-vaults
included. The SDK does not give an actor a first-factory adapter that calls a Mortise contract
(`v1MortiseFunctions` lists those functions), does not call the first factory, and gives access to an adapter with no
code yet only in the operation that creates it through `MortiseCallAdapterFactoryV2`. Calls that only take access
away pass this check.

`callStepFor` refuses a signature whose selector differs from the listed one and a wrong number of words, since
the adapter puts the listed selector in front of whatever words it gets. `takeover.propose` and
`takeover.accept` build the two calls of a two-step ownership handover of a contract to the vault, and
`contractControl` reads, at one block, whether the vault holds each contract: its owner, pending owner and
EIP-1967 admin or beacon. Roles and upgrade rights that do not follow the owner are not read and need their own
check.

## Pons v3 creator fees

A vault can be the creator fee recipient of a Pons v3 launch, with a keeper on a lease that may only claim the fees
into the vault. `ponsLaunch` reads the launch from the factory, `ponsMoveFees` is the recipient's one call that points
the fees at the vault, and `ponsClaimSpecs` is the keeper's list: `claim()` and `claimToken(asset)` with the asset
fixed, for the launch token and, for a launch quoted in an ERC-20, the quote token. Moving the recipient and
`ponsSetBuyback` stay with the root.

```ts
import { actions, callAdapterSetup, createCallAdapter, executeActions, ponsAssets, ponsClaimSpecs, ponsClaimSteps, ponsCredits, ponsLaunch, predictCallAdapter } from "@mortiseagentvault/sdk";

const launch = await ponsLaunch(client, TOKEN);
const specs = ponsClaimSpecs(launch);
const adapter = await predictCallAdapter(client, specs);
// Owner, in one root operation with the lease's calls: createCallAdapter(specs) and
// callAdapterSetup({ actor: LEASE, adapter, specs, enable: specs.map((_, i) => i) }).

// Keeper: claim every credit above zero (the escrow refuses a claim of zero).
const steps = ponsClaimSteps(launch, await ponsCredits(client, VAULT, ponsAssets(launch)));
if (steps.length) await executeActions(client, keeperWallet, VAULT, [actions.call(adapter, steps)], { lease: LEASE });
```

To split the fees, `ponsSplitSetup` gives the owner's calls for one root operation: the sub-vault module, new
sub-vaults linked to the vault, the family transfer adapter for the keeper and a cap per asset and day.
`ponsSplitRun` gives the keeper's run: the claims, then each part's share of what was claimed, in basis points that
add up to 10,000, up to the cap left in the current window. The shares are the keeper's setting; the Gate holds the
moves to the vault's linked sub-vaults and to the cap.

```ts
import { ponsSplitRun, ponsSplitSetup } from "@mortiseagentvault/sdk";

const { children, calls } = await ponsSplitSetup(client, { vault: VAULT, actor: LEASE, launch, create: 2, caps: [{ asset: zeroAddress, limit: parseEther("1") }] });
const run = await ponsSplitRun(client, { vault: VAULT, actor: LEASE, adapter, launch, parts: [{ to: children[0], bps: 7000 }, { to: children[1], bps: 3000 }] });
if (run.actions.length) await executeActions(client, keeperWallet, VAULT, run.actions, { lease: LEASE });
```

## Owner checks

Calls that only take access away, so under the timelock they run at once:

- `agentCutOff(client, vault, agent)` gives every call that cuts an agent off: it removes the agent, takes away
  its adapter access and open floor, and turns off each module it keeps as keeper (`modulesOff`), since a module
  runs for the keepers its own state lists. A `MortiseAgentLeaseV2` of the vault keeps its modules on: it triggers
  only while the Gate names it. Modules whose state the SDK cannot read are listed in `unread`.
- `retiredAccess(client, vault)` lists the actors that may still use an adapter Mortise no longer offers
  (`retiredAdapters`: the Sushi adapter and the first 1inch adapter), with the calls that take that access away.
- `aaveV3Exposure(client, vault)` reads the vault's debt and health factor on the Aave adapter's pool (Kaskad)
  and the actors that may use the Aave adapter, with the calls that take that access away.

And two checks before a change is sent: `recoveryDelayRisk(recoveryDelay, timelockDelay, notice?)` (a recovery delay must
cover the timelock's delay plus `notice`, one day unless given, so the owner can see a request and the scheduled
`cancelRecovery` runs first), and
`capChangeWarning(current, next)` (a cap set with another period starts a fresh window; to tighten a cap, lower
the limit and keep the period).

Every root operation the SDK builds keeps Aave borrowing and the Aave adapter apart on one vault
(`assertAaveV3Separation`): it is not signed when it gives an actor the Aave adapter while the vault owes the
adapter's pool, has a credit delegation open there, opens a debt there in the same operation or has a call adapter
function on that borrows, withdraws, changes collateral or the efficiency mode, or delegates credit on that pool; when
it opens a debt there (a borrow on the vault's behalf, a flash loan left open as a debt, or credit delegation from the
vault) while an actor may still use the adapter or such a call adapter function is on; or when it turns such a
function on. Calls the vault makes through its own `execute` are read as its own, calls made for a sub-vault through
`subVaults.exec` are read for the sub-vault, a call that runs other calls through the vault's Safe module or
transaction path (`enableModule`, `execTransactionFromModule`, `execTransaction`, `executeFromExecutor`) is not
signed, and what the operation schedules on the vault's hook or any Mortise timelock is read after what runs at once.
For calls that only take access away, this check reads nothing from the chain. A locked vault's operation that
schedules a module removal of a type outside 1 to 4 is not signed either (`assertScheduledUninstallTypes`);
`decodeRootCall` and `scheduledRootCalls` read a root call's scheduled operations back.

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
While the seller still answers 402 and the payment is open, as a facilitator whose node does not see the
funding yet would, the same payment is sent again after 1, 2 and 4 seconds (`x402SendPaid`, also used by
`payX402WithKey`); it settles at most once.
A payment stays valid until the seller's `maxTimeoutSeconds`, at most an hour. A seller that collects only
once its work is verified names `extra.minValidSeconds`; its payment then stays valid for its
`maxTimeoutSeconds` and at least five minutes past its `minValidSeconds`, up to the day the contracts allow.
A seller whose minValidSeconds does not fit in that day is refused before anything is paid.
The seller's facilitator must accept a contract payer, as the official `@x402/evm` facilitator does. A
payment the seller never collects goes back to the vault after its deadline with `x402Escrow.reclaim(nonce)`,
which anyone may send. A failure after the payment's terms are fixed throws an `X402PaymentError` whose
`terms.nonce` is the one to reclaim, so a funded payment is never lost track of.

Some sellers settle only payments signed by a plain key. For them, `X402PayerAdapter` has the vault fund a
one-time key with exactly the price, once the key has signed the seller's authorization to a payee the owner
listed with a limit per payment:

```ts
import { payX402WithKey, x402Refund, type X402PayerLast } from "@mortiseagentvault/sdk";
import { generatePrivateKey } from "viem/accounts";

// Owner, once per seller: gate.setMarket(mortise.x402Payer, markets.x402PayerLimit(PAYEE, 5_000_000n), true)
const payerKey = generatePrivateKey(); // store it before paying
let last: X402PayerLast | null = null; // the key's last payment, stored with the key
const scan = { scannedTo: 0n, markets: new Set<`0x${string}`>() }; // the owner's listings read so far
const pay = () =>
  payX402WithKey(client, agentWallet, vault, url, {
    maxValue: 100_000n,
    payerKey,
    last,
    scan,
    onSigned: (l) => { last = l; }, // store it here: it is called before the vault funds the key
  });
await pay();
// Paying again from the same key, for a seller that ties credits to it:
await pay();
// What a payment the seller did not collect left with the key, once its validBefore has passed:
await x402Refund(client, agentWallet, vault, payerKey, last, (l) => { last = l; });
```

A payment the seller does not collect stays with the key until `x402Refund` sends it back, so a lost key loses
it. A signed authorization stays valid until its `validBefore`, so a key is funded again, or refunded, only once
its last payment was collected or has expired; `last`, replaced in `onSigned` before every funding and every
refund (a refund is an authorization of the key too), is what checks this. Run one payment or refund per key at a
time. The agent holds its payer keys, so the agent's USDG cap, shared with the other adapters it uses, bounds what
these keys can receive: give this adapter to an agent with a cap of its own sized for its payments.

`quantumSignal(client, vault)` reads the Bellwether signal (0 to 3) with its meaning, the highest fallen rung,
the pot and the speed tests, and with a vault, the level at which it follows the signal and whether a pause can
be sent now.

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
number: one per contract and one per rotation. `quantumHexFromPhrase` writes the same secret as a 64-character
hex key for a password manager, and `quantumPhraseFromHex` (or `quantumPhraseOf`, which takes either form) turns
it back into the phrase. The hex form has no checksum, so a wrong character gives another key; the SDK refuses to
sign with a key that is not the contract's current one.

```ts
import {
  generateQuantumPhrase, hssKeyFromPhrase, HssSigner, singleKeyRoot, ecdsaRootSigner,
  createLockedVault, buildLockedRootOp, initIndex, funds, sendUserOpToBundler, restoreChainFor,
  restoreCounterOf, restoreStart,
} from "@mortiseagentvault/sdk";
import { fileIndexStore } from "@mortiseagentvault/sdk/node";

const phrase = generateQuantumPhrase(); // write it down; it is the only backup of the HSS key
const hss = new HssSigner(hssKeyFromPhrase(phrase, 0));
const lockRoot = { root: singleKeyRoot(owner.address), ...hss.publicKey() };
const vault = await createLockedVault(client, wallet, lockRoot, 0n);
const store = fileIndexStore(STATE_DIR, hss.publicKey().quantumId);
const counter = restoreCounterOf(await restoreChainFor(client, phrase)); // public: no secret in it
await initIndex(store, { contract: vault, ...(await restoreStart(client, counter)) });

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
is restored with `numberPhraseRestore(client, sender, phrase)` (`checkRestore` first tells what would refuse the
restore), then `restoreIndex(store, contract, next, number, count)`, with `next` the contract's next index read in
the block the restore was numbered in, which starts the new store past anything signed elsewhere. Any account with
a little ETH sends and pays for the restore's transactions:

- one to MortiseRestoreCounter (`mortise.restoreCounter`), which reveals the next value of a hash chain only the
  phrase can build and so numbers the restore. Two restores at once always get different numbers;
- before and after it, one from the phrase's legacy counter account (`restoreCounterKey`), which retires every
  record SDK 0.3 keeps of the phrase.

Each record keeps the phrase's restore count from when it started. Pass the phrase's `RestoreCounter`
(`restoreCounterOf(chain)`, as `hss.counter`, or `counter` in a quantum agent's key) and a record stops signing
once the phrase was restored anywhere after it, so only the latest restore signs and two devices never reach the
same index. Once the phrase has a restore through the contract, the legacy key no longer retires anything. The
check reads only the latest block (the count and the contract's next index at one block, so a node behind the
others cannot mix old and new state), so any RPC serves it. Start a new key's record with
`initIndex(store, { contract, ...(await restoreStart(client, counter)) })`. This follows RFC 10033 on the state and
backup of hash-based signatures.

The count belongs to the phrase, not to one key: a restore of any key of the phrase retires the records of all its
keys, on every device, the restoring one included. A device that holds several keys of one phrase (a lock vault
and an agent, say) numbers one restore and starts every key's record from it: `restoreIndex` for each, with the
same `number` and `count` and each contract's own next index at `block`. Each record starts past anything its own
contract signed, so this is safe.

A restore's number starts from the legacy account's count at the phrase's first restore through the contract, so
numbering the second and later restores of a phrase reads that block's state: it needs an RPC that keeps old state
(an archive node, such as Alchemy's). On one that does not, `numberPhraseRestore` refuses before sending anything.
It also refuses, before sending, a sender without the ETH for all three of its transactions. The number is final
once its block is: on a chain that reorders transactions after the fact, wait until the restore's block is safe
before signing with the restored record.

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

## Exit tanks

An exit tank is a second paymaster per vault that only the vault controls: nobody can freeze or empty it, and its
ETH goes back only to the vault. It pays only the root's way out: withdrawals to the destinations registered in the
vault's timelock, calls that pause the vault or take access away (switching an agent or module off, closing an
adapter, market or open trading, unlinking, sweeping a sub-vault), cancelling schedules, and calls that end a pause
or a recovery (or schedule them). Lowering a cap or raising a price floor tightens the vault too, but the exit tank
does not pay for it. So once the exit tank holds ETH and has its limits, and the timelock's destinations are synced
to it, a pause, or a gas tank emptied by someone else, never stops the owner from taking the funds out.

```ts
import {
  createExitTank, fillExitTank, exitTank, exitTankPaymaster, syncExitDestination, exitTankStatus,
} from "@mortiseagentvault/sdk";

await createExitTank(client, wallet, vault); // anyone may
// root call: exitTank.setLimits() (small defaults: 0.0005 ETH per operation, 0.002 ETH a day)
await fillExitTank(client, wallet, vault, parseEther("0.0003")); // anyone may, also while paused
await syncExitDestination(client, wallet, vault, destination); // after each timelock install, for each destination
const op = await buildLockedRootOp(client, vault, withdrawal, { ...options, paymaster: exitTankPaymaster(client, vault) });
```

The tank reads the timelock's destinations from its own copy: `exitTank.setDestination` puts a destination change
and the copy in one operation, and after a timelock is installed again `syncExitDestination` brings the copy up to
date. Under a timelock, `exitTank.setLimits` and `exitTank.setDestination` are scheduled like any other change.
`exitTankPaymaster` asks the tank itself whether an operation is a way out, sizes the tank's gas limit to the
operation, and checks its caps and ETH, before anything is signed. Through a bundler, an exit of many calls may be
refused at the bundler's gas estimate, also before anything is signed: split it into smaller operations.
`exitTank.scheduleResume` schedules an end to a pause or a recovery (unpause, unfreeze, cancelRecovery,
`exitTank.removeGuardians`), which the tank pays for both when scheduled and when run.

## Quantum agents

A quantum agent is an agent contract signed by an HSS key. New agents are co-signed (`MortiseCosignedAgent`,
v1.1): everything the agent does needs its HSS key and its co-signer, the account that sends its calls and pays
their gas. Neither key alone acts, rotates the HSS key or replaces the co-signer. The vault names the agent's
address in the Gate like any agent; the Gate applies every limit.

```ts
import {
  createCosignedAgent, predictCosignedAgent, sendAsQuantumAgent, quantumActReceipt, setAgentCosigner, actions,
} from "@mortiseagentvault/sdk";

const key = new HssSigner(hssKeyFromPhrase(agentPhrase, 0)); // a key no other agent or vault ever held
const agent = await predictCosignedAgent(client, cosigner.account.address, key.publicKey()); // owner: gate.setAgent(agent, until), adapters, caps
await createCosignedAgent(client, cosigner, cosigner.account.address, key.publicKey()); // { agent, created }
const hash = await sendAsQuantumAgent(client, cosigner, agent, { signer: key, store }, {
  kind: "execute", vault, actions: [actions.weth({ wrap: true, amount: parseEther("0.01") })],
});
const receipt = await quantumActReceipt(client, agent, hash);
await setAgentCosigner(client, cosigner, agent, { signer: key, store }, nextCosigner); // both keys
```

The Gate call is simulated as the agent before it is signed, so a call the Gate would refuse spends no index.
`sendAsQuantumAgent`, `quantumAgentStatus` and `rotateQuantumAgent` serve agents made before 0.4.0
(`MortiseQuantumAgent`, v1) as well; `quantumAgentVersion` tells them apart. To move a vault from a v1 agent to a
co-signed one, `moveAgentCalls(client, vault, oldAgent, newAgent, { until, adapters, tokens })` gives the calls
for one root operation: the new agent named with the old one's adapters, open markets, caps and open floor, and
the old one removed. The new agent's caps start a fresh window. A first-factory call adapter that calls a Mortise
contract is left behind.

From 1.3.0 the SDK makes only co-signed agents: `createQuantumAgent` throws, and a root operation that names a
deployed v1 agent is not signed. A v1 agent already named keeps working until its end date; move it before then.

## Upgrading from 0.3

- Restores are numbered by `numberPhraseRestore` (it replaces `numberRestore`, `numberRestoreAt` and
  `restoreFunding`), and `restoreIndex` takes the restore's `count` as a fifth argument.
- `hss.counter` and a quantum agent key's `counter` take a `RestoreCounter` (`restoreCounterOf`), not an address;
  `restoreState` and `restoreStart` replace `restoreGeneration`.
- Update every device that holds a phrase before restoring the phrase with 0.4. An SDK 0.3 device numbers restores
  with the legacy account alone: one that restores while a 0.4 restore runs, or after it, keeps signing next to the
  restored device.
- New quantum agents are co-signed (`predictCosignedAgent`, `createCosignedAgent`); agents made with 0.3 keep
  working.

## Private AI credit

`@mortiseagentvault/sdk/credit` lets a vault's agent ask language models on [private credit](../private-credit): the
vault prepays USDG, and the model server cannot tell which vault pays for a session. It needs Node, for a thread and a
few files. The agent that holds the credit, makes the proofs and checks what the server signs is a WebAssembly module in
the package, so there is nothing to compile.

```ts
import { creditPool, gate, markets, mortise, sendActions } from "@mortiseagentvault/sdk";
import { VaultCredit } from "@mortiseagentvault/sdk/credit";

// The owner allows it, once: the adapter, its market, and at most 25 USDG in 30 days.
const allow = [
  gate.setAdapterAccess(agent, mortise.credit, true),
  gate.setMarket(mortise.credit, markets.credit(), true),
  gate.setCap(agent, USDG, creditPool.limit, 30n * 86_400n),
];

// The agent. The folder is for its user only, and holds the credit of any number of vaults.
const credit = new VaultCredit({ dir: "/home/you/.mortise/credit", vault, rpcUrl });
const { action } = await credit.buy(5_000_000n); // 5 USDG
await sendActions(client, wallet, vault, [action]);

// About 17 minutes later, once the purchase is final on Ethereum:
const [model] = await credit.models();
const answer = await credit.ask({ model: model!.id, messages: [{ role: "user", content: "Hello" }], maxTokens: 500 });

// Or a session for any client of the chat completions API, good for an hour or its limit.
const session = await credit.session(); // { url, key, ends, limit, note }

const { action: close } = await credit.close(session.note);
await sendActions(client, wallet, vault, [close]); // brings back to the vault what is left
```

Opening a session and closing credit take a proof, some seconds of one processor; asking takes none. `notes()` tells what
the vault holds and until when each part opens sessions (`lastSession`) and has to be closed (`expiry`, 30 days after it
was bought: what is left then goes to the pool's server). Nothing here closes it by itself; the
[MCP server](../mcp#private-ai-credit) does. `escape(note)` leaves without the server, and `ownerCall` in its result and
in `close`'s is the call for the vault's root to make when the agent may not. `overcharged` lists sessions the server
charged more for than their answers told. `backup` names the two files that bring the credit back on another machine;
from the seed alone it is found again by the first call.

A close names the purchase it closes, so leave some hours between the last session and it. Any purchase in the pool may
be the one that pays for a session: the more of them there are, the less a session tells.

The module is built from [`private-credit/agent`](../private-credit/agent) and its hash is recorded there:
`build-wasm.sh` checks that the sources give the same file.

## Tenny

Tenny, the agent of Mortise, opens and seals Bellwether speed tests, maps every day which rights to change
contracts on Robinhood Chain sit behind ECDSA keys whose public key is on chain, and answers questions from that
data. These functions read its public API with `fetch`; they need no client, key or chain.

```ts
import { askTenny, getExposureMap, getTennyReport, getTennyStatus, tennyVaultCheck } from "@mortiseagentvault/sdk";

const status = await getTennyStatus(); // the Bellwether signal and ladder, Tenny's vault, lease and gas
const report = await getTennyReport(); // or getTennyReport("2026-12-21")
const map = await getExposureMap(); // totals only, never the address of a holder
const vault = await tennyVaultCheck("0x1B0c43eC6afb293dC07D67Ee1d5C65Cb11BB0A70");
const answer = await askTenny("What is the Bellwether signal now?");
```

`listTennyReports` and `listExposureMaps` give the days that have a report or a map. A refusal throws
`TennyApiError` with the HTTP status: 404 for a day with no data, 429 when one sender asks too often, 503 when
Tenny is busy or the answers for the hour or the day are used up. `baseUrl` in the options points at another Tenny API.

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

The credit tests run the pool, its server and the USDG code of Robinhood Chain on a local chain, and play only the model
provider. They need what [`private-credit`](../private-credit#running) needs; set `CREDIT_STAND=1` to run them, and
`CREDIT_KILL=1` for the one that kills an agent before and after each of its requests.

The Tenny tests read a Tenny API; set `TENNY_TEST_URL=https://tenny.mortiseagentvault.xyz` to run them.

## License

MIT
