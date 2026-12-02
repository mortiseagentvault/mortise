# Mortise SDK

TypeScript client for [Mortise](../README.md) vaults on Robinhood Chain (chain id 4663). It builds on
[viem](https://viem.sh) and covers both sides of a vault:

- **Owner side.** Root userOps for ERC-4337 EntryPoint v0.7: vault creation, Gate settings, the timelock,
  sub-vaults, recovery and gas-sponsor mode, signed by one key, several keys or a passkey.
- **Agent side.** Actions for every adapter, simulation, execution through the Gate, module triggers and a
  read of what an agent may still do.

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

`actions.*` encodes the input of each adapter: Uniswap v3 and v4 swaps and positions, Morpho Blue,
ERC-4626, Pons, Flap, Across, WETH, listed transfers and family transfers. `markets.*` gives the
market id the owner allows for each of them.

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
