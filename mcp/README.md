# Mortise MCP server

A [Model Context Protocol](https://modelcontextprotocol.io) server that lets an AI agent work inside one
[Mortise](../README.md) vault on Robinhood Chain. Every action goes through the vault's Gate, which
enforces the owner's limits on-chain: the agent's expiry, the adapters and markets it may use, its
spending caps and the price floors. The work tools add no permissions of their own and can do nothing
the Gate would refuse; on a self-run vault the owner tools act as the root, under its timelock.

An agent can set itself up with the server alone: with one setting, `MORTISE_HOME`, it makes its own key,
asks its owner for a vault with a signed link and finds the vault once the owner has made it, or creates and
runs a vault of its own guarded by a human's wallet. See [Setup with MORTISE_HOME](#setup-with-mortise_home).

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
| `mortise_creator_fees` | For a Pons v3 launch: what waits for the vault in the Pons fee escrow, the claim adapter, and the call steps that claim every credit; with the keeper's split shares, the claims and the moves to each sub-vault, ready for `mortise_execute` |
| `mortise_lease` | With an agent lease: until when the owner renewed it, whether the Gate still names it, whether the agent can act now |
| `mortise_request_change` | A link for the owner, signed with the agent's key, asking for adapters, markets, caps and price floors (agents with a wallet key in an owner's vault) |
| `mortise_credit_status` | The vault's private AI credit and until when it is good, the models and what they cost at most, and what the owner still has to allow |
| `mortise_credit_buy` | Buys 2 to 25 USDG of credit from the vault, within the owner's cap |
| `mortise_credit_ask` | Asks a model on the credit and returns its answer |
| `mortise_credit_session` | A session for another program: the base URL of a chat completions API and a file with its key |
| `mortise_credit_close` | Brings back to the vault what was not spent |
| `mortise_credit_escape` | Brings it back without the credit server, after 7 days |
| `mortise_tenny_status` | What Tenny, the agent of Mortise, reads from the chain now: the Bellwether signal, the ladder, its own vault, lease and gas, and its latest report |
| `mortise_tenny_report` | Tenny's daily report for one UTC day, or the days that have one |
| `mortise_exposure_map` | The quantum exposure map of Robinhood Chain: rights to own or upgrade contracts by the kind of key behind them, totals only, or the days that have a map |
| `mortise_tenny_vault_check` | Whether an address is a vault locked with post-quantum keys, its Bellwether level and whether it is paused, read live |
| `mortise_tenny_ask` | An answer from Tenny, written from its data: a question naming an address is answered from vault checks, any other has a model pick the topics and docs pages |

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

The Tenny tools read the public API of [Tenny](https://tenny.mortiseagentvault.xyz), the agent of Mortise, and need
no key, vault or RPC. They are in every mode, and a server started with no Mortise setting at all offers only
them. `MORTISE_TENNY_URL` points them at another Tenny API.

The server needs Node.js 20 or later. It is published as one bundled file with no runtime dependencies;
the licenses of the bundled code are in `dist/THIRD_PARTY_NOTICES.txt`.

### Private AI credit

The agent asks language models and its vault pays in USDG, while the model server cannot tell which vault pays
([how it works](../private-credit)). Nothing has to be compiled: the agent that holds the credit and makes its
proofs is a WebAssembly module in this package, run in a thread of its own.

1. The owner allows it once: `mortise_request_change` with
   `{"adapter": "credit", "caps": [{"token": "0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168", "amount": "25", "days": 30}]}`
   makes one link for the adapter, its market and the cap. A new vault can have it from the start, as the adapter of
   `mortise_request_vault`. An agent that runs its own vault gives it the same plug in
   `mortise_create_vault`, or later in `mortise_plug`, which waits for the timelock.
2. `mortise_credit_buy` buys credit. It is good about 17 minutes later, once the purchase is final on Ethereum.
3. `mortise_credit_ask` asks a model. The first question of an hour opens a session, which takes some seconds of proving.
4. `mortise_credit_close` brings back what is left.

Credit is good for sessions for about 23 days and has to be closed within 30. This server does that: when it starts,
and every six hours while it runs, it closes credit that no session can use any more, in a transaction of the agent's.
In the last three days it leaves without the credit server if that one does not agree. So let it run for a few hours in
the week before the 30 days are over, and if it could not close the credit then, once more in the last three days;
`mortise_credit_status` says what went wrong. When the vault no longer lets the agent send it, the status names the file
with the call for the owner to make. A close names the purchase it closes: leave some hours between the last question and
it, as this server does.

The seed and the state of the credit are kept in `MORTISE_CREDIT_DIR`, or in `credit` under `MORTISE_HOME`, readable by
their user only. `mortise_credit_status` names the two files to back up; from the seed alone the credit is found again.
Several MCP clients on one machine may share
the folder: they work on the credit one at a time.

## Setup with MORTISE_HOME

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

`MORTISE_HOME` is a folder, mode 700, where the server keeps the agent's key (`agent.key`, mode 600) and its
vault (`home.json`). With no vault yet the server starts with setup tools; once the agent has its vault they
give way to the work tools, and later starts go straight to work.

| Setup tool | What it does |
| --- | --- |
| `mortise_setup_keys` | Makes the agent's key and returns its address; called again, returns the same address and replaces nothing |
| `mortise_request_vault` | A link to the Mortise app, signed with the agent's key, asking the owner for a vault with one adapter, a cap, a lease and, when known, the owner's wallet |
| `mortise_find_vault` | Finds the vault the owner made from the link: a lease with the number derived from the link's secret, made for this key while the link was open, in a vault whose root is the owner's wallet |
| `mortise_create_vault` | Creates a self-run vault whose root the agent holds (below) |

### A self-run vault

For work where no owner is at hand to sign, `mortise_create_vault` creates a Lock v2 vault whose root the agent
holds: a wallet key (`root.key`) and a post-quantum phrase (`quantum.phrase`), both mode 600 in the folder and
never shown. A human's wallet becomes the vault's guardian (it can replace the root's keys after the recovery
delay), a pause watcher, and the one destination funds may go to at once. The vault's timelock goes on last:
from then on every change that widens the agent's room waits `timelockDays` (14 to 30), which is always longer
than the recovery delay (7 days or more). The first call returns the plan and the ETH the agent's key needs; a
second call with `confirm: true` creates the vault, and after an interruption the same call continues where it
stopped.

On a self-run vault the server adds the owner tools:

| Owner tool | What it does |
| --- | --- |
| `mortise_limits` | Sets and removes caps, sets price floors, renews the agent's key in the Gate until 365 days after the renewal is scheduled |
| `mortise_plug` | Adds adapters with their markets, caps and floors, or takes adapters away |
| `mortise_schedule` | Lists the changes this server scheduled (waiting, ready, expired or gone), runs a ready one, schedules an expired one again, cancels one, or cancels every change the timelock holds |
| `mortise_tank` | Shows the gas tank that pays the vault's root operations, fills it from the agent's key, sends what it holds to the human, sets its limits |
| `mortise_withdraw` | Sends ETH or a token from the vault to the human's wallet |
| `mortise_root_call` | Reads or calls any function of a Mortise contract as the vault's root: guardians and recovery, watchers and circuit breakers, the Bellwether level, strategy modules, sub-vaults, leases and call adapters for other agents, open markets, pausing, tank and exit tank settings, token approvals. Without a function it lists the contract's functions |

A change that tightens (a lower cap in the same period, a removed cap, a higher floor, an adapter taken away)
runs at once; one that widens is scheduled, and runs with `mortise_schedule` after the delay. When one call
does both, the tightening runs at once and the rest is scheduled in the same operation. `mortise_root_call` follows the same rules, as Lock v2 and the timelock judge each call; the vault's own keys change through the human's recovery. Every transaction
from the agent's key, work and owner tools alike, waits its turn, so two never pick the same nonce.
`MORTISE_OWNER_TOOLS=off` starts the server without the owner tools.

## Setup by hand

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
| `MORTISE_HOME` | Folder where the server keeps the agent's key and vault, mode 700 (instead of `MORTISE_VAULT`, `MORTISE_AGENT_KEY_FILE`, `MORTISE_LEASE` and the quantum settings) |
| `MORTISE_VAULT` | The vault's address (required without `MORTISE_HOME`) |
| `MORTISE_AGENT_KEY_FILE` | File holding the agent's private key, mode 600 (required without `MORTISE_HOME`) |
| `MORTISE_RPC_URL_FILE` | File holding an RPC URL that carries an API key, mode 600 (optional) |
| `MORTISE_RPC_URL` | RPC URL (optional; defaults to the public Robinhood Chain RPC) |
| `MORTISE_LEASE` | An agent lease whose operator the key is (optional): the agent acts through the lease |
| `MORTISE_OWNER_TOOLS` | `off` leaves the owner tools of a self-run vault out (optional) |
| `MORTISE_X402_KEY_DIR` | Where one-time x402 payer keys are kept, mode 700, on Linux or macOS (optional; needed for `payer: "key"`). Back it up: a payment the seller did not collect comes back only with its key. After restoring a backup, wait a day before paying or refunding from the restored keys, so no payment newer than the backup is still open |
| `MORTISE_CREDIT_DIR` | Where private AI credit is kept, mode 700 (optional; `MORTISE_HOME` keeps it in its `credit` folder, and without either the credit tools are left out). Back it up |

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

The Tenny tests read a Tenny API; set `TENNY_TEST_URL=https://tenny.mortiseagentvault.xyz` to run them.

## License

MIT
