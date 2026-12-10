# Security policy

## Reporting a vulnerability

Report a vulnerability through a [private security advisory](https://github.com/mortiseagentvault/mortise/security/advisories/new) on this repository. Do not open a public issue, pull request or discussion for it.

A useful report names:

- the contract and its address, or the package and its version;
- the function or path involved;
- what an attacker can do, and under which conditions;
- a proof of concept, ideally a Foundry test on a fork of Robinhood Chain mainnet.

The report stays private while the issue is confirmed and a fix or mitigation is prepared. The advisory is published once users are protected, with credit to the reporter unless the reporter prefers otherwise.

## Scope

- The Mortise contracts deployed on Robinhood Chain mainnet (chain 4663), at the addresses in [`deployments/4663.json`](deployments/4663.json).
- The contracts in [`src/`](src) on the `main` branch.
- The npm packages [`@mortiseagentvault/sdk`](https://www.npmjs.com/package/@mortiseagentvault/sdk) and [`@mortiseagentvault/mcp`](https://www.npmjs.com/package/@mortiseagentvault/mcp), latest version.

Out of scope: code in `lib/`, which belongs to its upstream projects and should be reported there, and the protocols that Mortise adapters call.

## Supported versions

Mortise contracts are immutable, so a fix ships as a new contract or module that vaults opt into. For the SDK and the MCP server, fixes go into the latest release.

## Security model

How the Gate, the post-quantum lock, the guardians and the timelock protect a vault is described in the [security docs](https://docs.mortiseagentvault.xyz/reference/security).
