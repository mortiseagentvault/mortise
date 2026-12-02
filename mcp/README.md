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
| `mortise_vault` | Gate and pause state, timelock delay, family, ETH balance |
| `mortise_balances` | The vault's balances of ETH and the tokens given |
| `mortise_min_rate` | The owner's price floor for selling one token for another |
| `mortise_simulate` | Runs actions without sending them; returns the markets used or the reason for a refusal |
| `mortise_execute` | Sends actions to the Gate in one transaction, after simulating them |
| `mortise_trigger` | Runs a due step of the DCA, automation or rebalance module, as its keeper |

Actions cover WETH, Uniswap v3 and v4 swaps and positions, Morpho Blue, ERC-4626, Pons, Flap, Across,
listed transfers and family transfers. Amounts are integer strings in the token's smallest unit.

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

The server refuses to start when:
- the key file is readable or writable by other users;
- the vault does not exist;
- the RPC serves another chain;
- the key is one of the vault's root keys or guardians.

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
