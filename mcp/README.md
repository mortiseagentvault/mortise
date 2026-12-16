# Mortise MCP server

A [Model Context Protocol](https://modelcontextprotocol.io) server that lets an AI agent work inside one
[Mortise](../README.md) vault on Robinhood Chain. Every action goes through the vault's Gate, which
enforces the owner's limits on-chain: the agent's expiry, the adapters and markets it may use, its
spending caps and the price floors. The server adds no permissions of its own and can do nothing the
Gate would refuse.

## Tools

| Tool | What it does |
| --- | --- |
| `mortise_permissions` | Whether the agent is live and until when, the adapters it may use, the cap left per token |
| `mortise_vault` | Gate and pause state, timelock delay, family, ETH balance, quantum lock and gas tank, signatures left |
| `mortise_balances` | The vault's balances of ETH and the tokens given |
| `mortise_min_rate` | The owner's price floor for selling one token for another |
| `mortise_simulate` | Runs actions without sending them; returns the markets used or the reason for a refusal |
| `mortise_execute` | Sends actions to the Gate in one transaction, after simulating them |
| `mortise_trigger` | Runs a due step of the DCA, automation, rebalance or compound module, as its keeper |
| `mortise_pay_x402` | Pays an x402 resource from the vault in USDG, to a seller the owner listed, through the Mortise escrow or a one-time payer key |
| `mortise_x402_reclaim` | Takes back an escrow payment the seller never collected, after its deadline |
| `mortise_x402_refund` | Sends back what a one-time payer key holds: a payment the seller never collected, after its deadline |
| `mortise_x402_keys` | The stored one-time payer keys by address, what each holds and whether its last payment is still open |
| `mortise_quantum_signal` | The Bellwether signal (0 to 3) and its meaning, and the level at which this vault follows it |
| `mortise_call_adapters` | The call adapters the agent may use, with each listed function, its limits, whether the vault turned it on and when it may run next |
| `mortise_creator_fees` | For a Pons v3 launch: what waits for the vault in the Pons fee escrow, the claim adapter, and the call steps that claim every credit |
| `mortise_lease` | With an agent lease: until when the owner renewed it, whether the Gate still names it, whether the agent can act now |

Actions cover every Mortise adapter: swaps on Uniswap v2, v3 and v4, PancakeSwap v3 and Infinity, Aero
Slipstream, 1inch, Pons and Flap; Uniswap v3 and v4 and Aero positions; Morpho Blue (supply, and
borrowing under a listed ceiling), Aave v3, Lista Lending, ERC-4626, Beefy, Pendle PT and the Priors pool;
Across, LayerZero and Chainlink CCIP; Lighter margin; the vault's ERC-8004 identity; WETH, listed transfers
and family transfers. Amounts are integer strings in the token's smallest unit.

The `call` kind runs functions of a protocol's own contracts through a call adapter (`MortiseCallAdapterV2`, or one
the first factory made) that the owner made for the vault: each step names a function by its index in the adapter's list and gives its
`signature` and `values`, or the raw argument words in `args`. Before anything is signed, the server reads the
adapter's list from the chain and refuses an adapter no Mortise factory made, an index the list does
not have, a signature with another selector and a word count that does not match. The adapter and the Gate then
check the rest: the argument rules, the most ETH per call, the time between calls, the markets the vault turned
on and the caps.

`mortise_pay_x402` refuses a price above the `maxValue` the agent gives. While the seller still answers 402 and
the payment is open, the same payment is sent again after 1, 2 and 4 seconds; it settles at most once. By default it pays through the escrow,
for sellers whose x402 facilitator accepts a contract payer (ERC-1271), as the official x402 facilitator does.
With `payer: "key"` it pays from a one-time key that the vault funds with exactly the price, for sellers that
settle only payments signed by a plain key. The owner lists such a seller with a limit per payment
(`markets.x402PayerLimit`), and the server keeps each key and the record of its last payment in
`MORTISE_X402_KEY_DIR`; a key never appears in a tool's output. `payerAddress` pays again from a stored key, for
sellers that tie credits or rented machines to the key that paid. A key is funded again, or refunded, only once
its last payment was collected or has expired, and one payment or refund holds a key at a time, also between
servers that share the directory on one machine, through a `<address>.busy` file; a server stopped during one
leaves that file, which keeps the key held until it is removed by hand. The agent holds these keys, so its USDG cap bounds what they can
receive: give the agent a cap sized for its payments.

The server needs Node.js 20 or later. It is published as one bundled file with no runtime dependencies;
the licenses of the bundled code are in `dist/THIRD_PARTY_NOTICES.txt`.

## Setup

1. The owner adds the agent's address to the vault with `gate.setAgent` and grants adapters, markets and
   caps (see the [SDK](../sdk/README.md)).
2. Put the agent's private key in a file readable only by you, and give the key a little ETH for gas:

   ```sh
   install -m 600 /dev/null ~/.mortise-agent.key
   # write the key into the file with an editor; never paste it into a chat or a command line
   ```

3. Add the server to your MCP host:

   ```json
   {
     "mcpServers": {
       "mortise": {
         "command": "npx",
         "args": ["-y", "@mortiseagentvault/mcp"],
         "env": {
           "MORTISE_VAULT": "0xYourVault",
           "MORTISE_AGENT_KEY_FILE": "/home/you/.mortise-agent.key"
         }
       }
     }
   }
   ```

| Variable | |
| --- | --- |
| `MORTISE_VAULT` | The vault's address (required) |
| `MORTISE_AGENT_KEY_FILE` | File holding the agent's private key, mode 600 (required) |
| `MORTISE_RPC_URL_FILE` | File holding an RPC URL that carries an API key, mode 600 (optional) |
| `MORTISE_RPC_URL` | RPC URL (optional; defaults to the public Robinhood Chain RPC) |
| `MORTISE_LEASE` | An agent lease whose operator the key is (optional): the agent acts through the lease |
| `MORTISE_X402_KEY_DIR` | Where one-time x402 payer keys are kept, mode 700, on Linux or macOS (optional; needed for `payer: "key"`). Back it up: a payment the seller did not collect comes back only with its key. After restoring a backup, wait a day before paying or refunding from the restored keys, so no payment newer than the backup is still open |

### An agent on a lease

With `MORTISE_LEASE`, the key is the operator of an agent lease (`MortiseAgentLeaseV2`) and every call goes
through the lease. The vault names the lease in its Gate, so the owner's limits apply to it, and the lease lets
the operator act only while the owner keeps renewing it: when renewals stop, the agent stops by itself, with no
transaction from the owner. The server checks at start that the lease was made by a Mortise lease factory,
for this vault and this key; `mortise_lease` reports how long it has left and which factory made it (`version`).

### A quantum agent

A quantum agent signs with a hash-based HSS key from its own 24-word backup phrase instead of an ECDSA key,
and needs a second key for everything it does: its co-signer, the relayer account that sends its calls and pays
their gas. Neither key alone acts, rotates the HSS key or replaces the co-signer. The owner names the agent's
address in the Gate as for any agent (the [SDK](../sdk/README.md)'s `predictCosignedAgent` gives it before it
exists). On its first start the server creates the agent contract, with the relayer paying.

Make the agent's keys on the machine it runs on:

```sh
npx -y @mortiseagentvault/mcp quantum-new ~/.mortise
```

It writes a new phrase (`agent.phrase`) and relayer key (`relayer.key`), both mode 600, and an empty index
directory (`hss`), and prints the agent's address and the relayer's. It never replaces files that exist and
never prints the phrase: copy it from `agent.phrase` to an offline backup.

| Variable | |
| --- | --- |
| `MORTISE_QUANTUM_PHRASE_FILE` | File holding the agent's 24-word phrase, or the same secret as a 64-character hex key, mode 600 (instead of `MORTISE_AGENT_KEY_FILE`) |
| `MORTISE_QUANTUM_STATE_DIR` | Where the key's used indices are recorded; never back it up, sync or copy it |
| `MORTISE_RELAYER_KEY_FILE` | File holding the relayer's private key, mode 600: the agent's co-signer; it needs a little ETH |
| `MORTISE_QUANTUM_KEY_NUMBER` | Which key of the phrase the agent holds (optional; default 0) |
| `MORTISE_QUANTUM_AGENT` | The agent's address (optional; by default the one its first key and co-signer give). An agent made before 0.4.0 runs as before. Required once the agent's co-signer was changed or its key rotated, since its address no longer follows from them; the server names the agent when it is missing |
| `MORTISE_QUANTUM_RESTORE` | `1` for one start only: restoring the phrase on a machine without the key's record, or continuing past 64 signed calls that will never land |

A one-time HSS key must never sign twice, so the server records every index before it signs and refuses to
start without the key's record, unless told it is a restore. A restore is numbered on chain (the relayer
pays for small transactions: one to the restore counter, and before and after it one that retires SDK 0.3's records
of the phrase) and starts past anything the phrase signed elsewhere. Restoring a phrase that was restored before
reads an old block, so it needs an RPC that keeps old state (an archive node, such as Alchemy's); on one that does
not, the server refuses before sending anything.

The server refuses to start when:
- the key file is readable or writable by other users;
- the vault does not exist;
- the RPC serves another chain;
- the key (or the relayer's) is one of the vault's root keys or guardians, or the quantum agent's HSS key is
  the vault's own;
- a quantum agent's key has no record on this machine and no restore was asked for.

Neither the key nor the RPC URL ever appears in its output or errors.

## Tests

The tests start the server over stdio with the official MCP client, against the live Mortise contracts
on a local fork of Robinhood Chain mainnet. They run the built server, the same file that is published.
From the repository root, with Foundry's `anvil` on the `PATH`:

```sh
npm install
npm run build
npm test -w mcp
```

## License

MIT
