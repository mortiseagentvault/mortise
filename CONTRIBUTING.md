# Contributing to Mortise

Bug reports and feature requests are welcome through the [issue forms](https://github.com/mortiseagentvault/mortise/issues/new/choose). Security issues go through a [private security advisory](https://github.com/mortiseagentvault/mortise/security/advisories/new), as described in [SECURITY.md](SECURITY.md).

## Build and test

Foundry with solc 0.8.28, and Node.js for the SDK, the MCP server and the SLH-DSA signing tool used by the tests.

```bash
git clone --recursive https://github.com/mortiseagentvault/mortise.git
cd mortise
npm install
forge build
ALCHEMY_RPC=<archive-rpc-url> FORK_BLOCK=<recent-block> forge test
```

The tests run against the real contracts on Robinhood Chain mainnet, never mocks. Which suites need an archive endpoint, which fork a pinned block, and how to run Halmos are listed under [Build and test](README.md#build-and-test) in the README.

## Pull requests

- Keep one change per pull request, with its tests.
- Contract changes come with fork tests against the real protocols they reach, and Halmos properties where the change touches the Gate's rules or a module's limits.
- `forge build` and `forge lint` must report no findings.
- Mortise contracts are immutable once deployed: a change to a live contract ships as a new contract or module.

## License

Contributions are released under the [MIT License](LICENSE).
