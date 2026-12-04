<p align="center">
  <img src="assets/mortise.svg" width="72" height="72" alt="Mortise">
</p>

<h1 align="center">Mortise</h1>

<p align="center">
  A vault built for AI agents on Robinhood Chain.<br>
  Plug in what it should do, unplug what it shouldn't, and the funds never move.
</p>

<p align="center">
  <a href="https://robinhoodchain.blockscout.com"><img src="https://img.shields.io/badge/Robinhood%20Chain-4663-10142E" alt="Robinhood Chain 4663"></a>
  <a href="https://eips.ethereum.org/EIPS/eip-7579"><img src="https://img.shields.io/badge/ERC--7579-modular%20account-5E5CE6" alt="ERC-7579"></a>
  <a href="https://github.com/safe-global/safe-smart-account"><img src="https://img.shields.io/badge/Safe-1.4.1-10142E" alt="Safe 1.4.1"></a>
  <a href="test/MortiseHalmos.t.sol"><img src="https://img.shields.io/badge/Halmos-54%20checks%20passing-5E5CE6" alt="Halmos: 54 checks passing"></a>
  <a href="certora"><img src="https://img.shields.io/badge/Certora-9%20rules%20verified-5E5CE6" alt="Certora: 9 rules verified"></a>
  <a href="foundry.toml"><img src="https://img.shields.io/badge/Solidity-0.8.28-3E4248" alt="Solidity 0.8.28"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-3E4248" alt="MIT license"></a>
</p>

<p align="center">
  <a href="#modular-flexible-seamless">Overview</a> ·
  <a href="#how-it-works">How it works</a> ·
  <a href="#repository-layout">Layout</a> ·
  <a href="#build-and-test">Build and test</a> ·
  <a href="#components-in-detail">Components</a> ·
  <a href="#deployment">Deployment</a> ·
  <a href="#sdk-and-mcp">SDK and MCP</a> ·
  <a href="#security">Security</a>
</p>

## Modular, flexible, seamless

Mortise gives an AI agent real spending power over a vault while the owner decides, piece by piece,
what that power covers. Permissions, protocols, strategies and limits plug into the vault and come
out again in a single signature. Plugging and unplugging never moves the assets.

- **Modular.** Agents, adapters, markets, strategy modules and limits are separate pieces the owner
  installs and removes one at a time. Removing a piece never touches the funds: there is nothing to
  withdraw, migrate or redeploy.
- **Flexible.** Any token with an allowed pool, curve, market or family transfer can be put to work:
  ETH, USDG, Robinhood stock tokens, launchpad tokens and any other ERC-20, measured by its real
  balance change. Agents trade on Uniswap v3 and v4 (hooked pools included), Pons V2 and Flap bonding
  curves, provide Uniswap v3 and v4 liquidity, lend on Morpho Blue, deposit into ERC-4626 vaults such
  as Morpho vaults, pay listed recipients and bridge out through Across. Strategy modules run scheduled
  and recurring payments, price triggers, take-profit and stop-loss, auto-compounding, rebalancing and
  dollar-cost averaging on their own. Pieces combine freely, and one vault splits into sub-vaults, one
  per agent or per strategy, each with its own agents and limits, that the vault runs and sweeps back
  in one call.
- **Seamless.** An agent calls the vault's Gate from its own address and pays its own gas: no key
  handover, no bundler, no transaction to co-sign. Every change the owner signs, and every
  revocation, takes effect in the same block.

Underneath, every agent action passes one policy engine, the Mortise Gate, before the vault runs
it. The Mortise contracts (factory, setup, root validator, Gate, timelock, sub-vaults, signer and
adapters) are immutable: no proxy, no admin key, no upgrade path.

## How it works

```mermaid
flowchart TB
    Agent(["AI agent or<br/>strategy module"])
    Owner(["Owner<br/>root key"])
    Gate["Mortise Gate<br/>policy engine"]
    Adapters["Adapters"]
    Vault["Vault<br/>Safe + Safe7579"]
    Router["Deposit router"]
    Uniswap["Uniswap v3 and v4<br/>swaps and liquidity"]
    Curves["Pons V2 and Flap<br/>bonding curves"]
    Morpho["Morpho Blue and<br/>ERC-4626 vaults"]
    Across["Across bridge<br/>listed routes"]
    Family["Sub-vaults"]
    Router -->|deposits| Vault
    Agent -->|actions| Gate
    Adapters -->|exact calls| Gate
    Gate -->|checked batch| Vault
    Owner -->|plug in / unplug| Vault
    Vault --> Uniswap
    Vault --> Curves
    Vault --> Morpho
    Vault --> Across
    Vault --> Family
```

1. The owner creates a vault and plugs in what the agent may do: which adapters, which markets,
   how much per token and period, and the lowest acceptable swap rate.
2. The agent, or a strategy module the owner installed, submits actions to the Gate.
3. For each action, an adapter turns it into the exact calls it needs and the tokens that may move.
4. The Gate checks every call against the adapter's declared rules and the owner's settings, runs
   the batch through the vault, then enforces spending limits, swap rates and zero leftover
   approvals on the real balance changes. If anything fails, nothing happens.
5. Unplugging is one signature. The funds stay in the vault, and the owner can always withdraw
   directly, without the Gate.

## What the owner controls

| Setting | What it decides |
|---|---|
| Root | One key or up to ten, ECDSA or passkey, and how many of them must sign. |
| Quantum lock | Optional. Every root operation also needs a hash-based signature (LMS/HSS, NIST SP 800-208), so a key broken by a quantum computer is not enough on its own. Agents choose the same protection one by one through a quantum agent. |
| Guardians | Who can replace a lost root, how many must agree, and how long the change waits (7 to 90 days). The root can cancel it. |
| Agents | Which addresses may act for the vault, and until when. Revoked or expired agents stop at once. |
| Adapters | Which protocol connectors each agent or module may use. |
| Markets | Which pools, curves and lending markets each adapter may use: a Uniswap v3 pool, a Uniswap v4 pool by its full key (hook included), a Uniswap v2 pair, a PancakeSwap v3 pool, a PancakeSwap Infinity pool by its full key (hooks included), an Aero pool, a token pair by direction for 1inch or Sushi, a Pons V2 curve, a Flap pair, a Morpho Blue market, a Morpho Blue market to borrow on with its loan-to-value ceiling, a Lista Lending market, an asset of the Aave v3 pool, Priors lending or borrowing on one agent identity, a Beefy CLM or vault, a Pendle market, the vault's Lighter account, the ERC-8004 identity registry, an ERC-4626 vault, a recipient for each token, an x402 payee, an Across route (destination chain, recipient, tokens and lowest rate), a LayerZero route (destination, recipient, lowest rate and highest fee), a CCIP route (destination chain, recipient, token and highest fee), and which tokens may move between family vaults. A listed market is open to every agent and module allowed that adapter; each keeps its own limits. |
| Open trading | Optional, per agent and per adapter. Open markets let the agent use any market the adapter accepts, such as any pool of the official Uniswap v3 factory or any Pons V2 curve, without listing each one; an open floor lets it swap pairs the owner never priced in either direction. Limits always apply, and so does every swap rate the owner set. Meant for a sub-vault funded for trading, where each limit is what the owner accepts to lose per period. |
| Limits | How much of each token each agent or module may spend per period. |
| Swap rates | The lowest output accepted per unit of input, per token pair, in raw units per 1e36 raw units of input, fine enough for a token worth a trillionth of a cent traded against a 6-decimal stablecoin. For Uniswap v3, Uniswap v4 and Aero liquidity, the two rates of a pair also bound the pool price at which liquidity is added or taken. |
| Strategy modules | Automations that propose actions on their own: tasks on a schedule or a Chainlink price, rebalancing between two tokens, dollar-cost averaging, compounding liquidity fees into their positions. A module learns who triggered it and accepts only the keeper the owner named; its actions pass the same checks as an agent's. |
| Sub-vaults | Separate vaults with no key of their own: the parent vault is their root. The owner creates one at a fixed address, funds it, gives it its own agents and limits, and sweeps it back in one call. One level deep. |
| Family | Linked vaults that can send funds to each other, and nowhere else through the family adapter. |
| Message signing | Optional ERC-1271 signing by the root, each signature bound to one vault through ERC-7739, so it cannot be used on another vault held by the same keys. Agents never sign. Off while a hook such as the timelock is installed. |
| Pause | One switch that freezes every agent and module. The vault or a pauser it names can press it; only the root lifts it. With `MortisePauseGuard` as its pauser, the vault can name several watchers and let anyone pause it once a Chainlink price leaves bounds the owner set. |
| Gas | Optional paymaster-only mode: every root operation must name a paymaster, not the zero address, so the vault's own ETH never pays gas. The vault's own gas tank can be that paymaster: the owner fills it with ETH and caps what it pays per operation and per day. |
| Timelock | Optional, and needs paymaster-only mode. Changes that widen what the vault allows, opening trading and anything done to a sub-vault included, wait a delay the owner picks (1 to 30 days); tightening, withdrawals of ETH, tokens and positions (ERC-721) to the owner's registered addresses, and funds and positions brought back from sub-vaults run at once. |

## Guarantees

| ID | Guarantee |
|---|---|
| I1 | Calls reach only targets the adapter declared, in a plain batch, never through delegatecall and never back into the vault. |
| I2 | The included adapters pay every output and position to the vault or its family, or to a recipient or bridge route the owner listed for that adapter, and grant no operator rights. Lighter deposits credit the vault's own Lighter account. x402 payments wait in the x402 escrow for their listed payee, and after the deadline anyone can send an uncollected payment back to the vault. Open trading never adds a recipient, a route, an ERC-4626 vault, a Lista Lending market, a Morpho borrowing ceiling, an x402 payee, a Priors identity to borrow on, a Beefy target or a Pendle market. |
| I3 | No approval the batch leaves behind can move funds: every ERC-20 approve in it must end at zero, and so must every approve on Uniswap's Permit2. A Permit2 run by another protocol, such as PancakeSwap's, can pull nothing afterwards, because the ERC-20 allowance to it is back at zero. |
| I4 | Without the optional signer, or while a hook such as the timelock is installed, the vault signs no ERC-1271 message, so no off-chain permit can move its funds. Otherwise only the root signs, and each signature is bound to that one vault. |
| I5 | Limits count raw balance changes, so fee-on-transfer and stock tokens are charged exactly. |
| I6 | Agents and modules cannot change settings, install modules or rotate the root; a pauser can only pause. Guardians replace the root only after their delay, which the root can cancel. |
| I7 | The root can always move the vault's assets directly, without the Gate, whatever the Gate, the adapters or the agents do. With the timelock, to its registered addresses at once and elsewhere after the delay. |
| I8 | Open trading never lifts a limit or a swap rate the owner set: a token with no limit cannot be spent, and an open floor applies only to pairs with no rate in either direction, ETH and WETH counted as one. |
| I9 | Only its parent runs a sub-vault, never the parent's agents, and the parent can never lose that control: a sub-vault never calls itself, Safe7579 or the module that holds it, so its modules never change. |
| I10 | On a vault that `MortiseQuantumCheck.isLocked` reports locked, no root operation runs and no ERC-1271 message is valid without the hash-based key, and no module or Safe entry outside the lock's set can act for it: an operation needs a valid HSS signature over it as well as the root's keys, a message only answers if such an operation approved its digest, and each one-time key signs once, never again on the same vault. The one other way to replace the root is guardian recovery, by guardians that are locked vaults with a root of their own, never sub-vaults, after the delay; while any guardian approval stands, the vault is not reported locked. |

## Repository layout

| Path | What it is |
|---|---|
| `src/` | The core: `MortiseFactory`, `MortiseSetup`, `MortiseRootValidator`, `MortiseGate`, `MortiseSubVaults`, the optional `MortiseTimelock` hook, `MortiseSigner` and `MortisePauseGuard`, `MortiseX402Escrow` for x402 payments, `MortiseDepositRouter`, `MortiseGasTanks`, and the quantum lock: `LmsVerifier`, `MortiseQuantumLock`, `MortiseQuantumAgent` and `MortiseQuantumCheck` |
| `src/adapters/` | `UniswapV3Adapter`, `UniswapV3LiquidityAdapter`, `UniswapV4Adapter`, `UniswapV4LiquidityAdapter`, `PonsV2Adapter`, `FlapAdapter`, `MorphoBlueAdapter`, `Erc4626Adapter`, `TransferAdapter`, `WethAdapter`, `AcrossAdapter`, `FamilyTransferAdapter`, `UniswapV2Adapter`, `PancakeV3Adapter`, `PancakeInfinityAdapter`, `AeroSlipstreamAdapter`, `OneInchAdapter`, `SushiAdapter`, `ListaLendingAdapter`, `AaveV3Adapter`, `PriorsAdapter`, `BeefyAdapter`, `PendleAdapter`, `AeroLiquidityAdapter`, `LighterAdapter`, `LayerZeroOftAdapter`, `CcipAdapter`, `MorphoBorrowAdapter`, `Erc8004Adapter`, `X402Adapter` |
| `src/modules/` | `AutomationModule`, `RebalanceModule`, `DcaModule`, `CompoundModule`, and the `ChainlinkPrice` and `ModuleBudget` libraries they share |
| `src/interfaces/` | `IMortise` (actions, plans, call rules, the adapter and module interfaces), `ISafe`, `IApprovals` |
| `test/` | Foundry tests on a fork of Robinhood Chain mainnet, the red team suite, fuzz tests and the Halmos properties |
| `certora/` | Certora specification, harnesses and configuration for the Gate |
| `script/` | `MortiseDeploy.s.sol`, which deploys Safe7579 v2.0.0 and every Mortise contract through CREATE2, and `Feeds.sol`, the Chainlink feeds the deposit router starts with |
| `tools/` | Scripts that pinned the dependencies and measured the chain's markets: Morpho bytecode check, market discovery, Uniswap v4 pool ranking; and `check-packages.mjs`, which installs the packed SDK and MCP server in an empty folder and fails unless `npm audit` finds nothing; `lms/`, the Python LMS/HSS reference that reproduces the RFC 8554 test cases and writes the test fixtures |
| `sdk/` | `@mortiseagentvault/sdk`, the TypeScript client for owners and agents, with its fork tests |
| `mcp/` | `@mortiseagentvault/mcp`, the MCP server that lets an AI agent act inside one vault, with its tests |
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
recent block.
`MortiseUniswapV2`, `MortisePancakeV3`, `MortisePancakeInfinity`, `MortiseAeroSlipstream`, `MortiseOneInch`,
`MortiseSushi`, `MortiseListaLending`, `MortiseAaveV3`, `MortisePriors`, `MortiseBeefy`, `MortisePendle`,
`MortiseAeroLiquidity`, `MortiseLighter`, `MortiseLayerZeroOft`, `MortiseCcip`, `MortiseMorphoBorrow`,
`MortiseErc8004`, `MortisePauseGuard`, `MortiseX402` and `MortiseCompound` fork `FORK_BLOCK` when it is set,
otherwise the block pinned in each suite. `MortiseQuantumLock`, `MortiseQuantumAgent`, `MortiseQuantumCheck` and
`MortiseGasTanks` fork `FORK_BLOCK`; `MortiseLms` needs no fork. The URL may carry an API key; nothing in the tests prints it.

```bash
FOUNDRY_PROFILE=halmos halmos --forge-build-out out-halmos --match-contract 'MortiseHalmosTest|MortiseHalmosVenuesTest|MortiseHalmosSubVaultsTest|MortiseHalmosAutomationTest|MortiseHalmosQuantumTest|MortiseHalmosQuantumAgentTest'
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
| `MortiseDeploy.t.sol` | The deployment script: every contract at its CREATE2 address and wired to the others, Safe7579 at its canonical address, a working vault from the deployed factory, a second run that changes nothing, every contract of the mainnet deployment found at its live address with its code unchanged, no vault or sub-vault left behind if created before Safe7579 exists, and vaults created straight through the Safe proxy factory still recognised |
| `MortiseUniswapV2.t.sol` | Uniswap v2 swaps from ETH to USDG and back on the WETH/USDG pair, paid to the vault within the limit and the swap rate, no allowance left, a swap below the rate refused |
| `MortisePancakeV3.t.sol` | PancakeSwap v3 swaps from ETH to USDG and back, no ETH left in the router, no allowance left, a swap below the rate refused |
| `MortisePancakeInfinity.t.sol` | PancakeSwap Infinity swaps from WETH to USDG and back on a CL pool, no allowance left, a swap below the rate stopped inside the router |
| `MortiseAeroSlipstream.t.sol` | Aero swaps from ETH to USDG and back, no ETH or WETH left in the router, a WETH swap with ETH parked in the router still spending its approval, a swap below the rate and an unlisted pool refused |
| `MortiseOneInch.t.sol` | 1inch `swap` and `unoswap` from ETH to USDG and back paying at least the swap rate; outputs sent elsewhere, a minimum below the rate, an unpriced pair, other router functions, Permit2, no-wrap and v3 hop flags, a wrong ETH amount or layout, a misdeclared output token and a pool that lies about its reserves refused; a route that keeps part of the output still paying the rate |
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
| `MortiseCompound.t.sol` | A Uniswap v3 WETH/USDG position earning fees from real swaps: the fees collected, then only the fees deposited back, cut to the limit; rounds closed without a deposit after the hour, below the least amounts, with fees in one token only and with dust left by the limit; another keeper, an adapter the module may not use and bad positions refused |
| `MortiseLms.t.sol` | The LMS/HSS verifier: RFC 8554 test cases 1 and 2, HSS vectors at the Mortise parameters from the Python reference with their gas, every fifth byte of a signature flipped, a wrong message, key or length, a leaf index out of range, and random bit flips |
| `MortiseQuantumLock.t.sol` | The quantum lock: the Solidity test signer equal to the Python reference, a vault born locked running hybrid operations, either signature wrong, indices only going up and spent by a failed call, the reserved indices only rotating, a rotation scheduled through the timelock inside the reserve, DELEGATECALL refused directly, through the vault's `execute` and through Safe7579, Safe self-calls, a temporary executor, the sub-vault module as a child and a module's onInstall or onUninstall called directly, alone or together, marking the vault for good while the lock's own modules do not, a direct onUninstall right before reinstalling the sub-vault module or the timelock clearing what an agent left without marking it, and only there, the lock refusing a root from a vault that does not list it, the lock's removal marking it, key changes voiding approvals, paymaster-only kept under a hook, an ECDSA vault moved to the lock in one operation, the signer answering only approved digests, recovery replacing both keys, voiding approvals and refusing a used key, and the timelock on the lock |
| `MortiseQuantumAgent.t.sol` | The quantum agent: acting through the Gate, spending the index of a refused call, refusing an expired call, the Gate getting exactly the signed gas from the least accepted gas limit to 64 above it (call sizes up to 60 KB, the Gate cold), a refusal with 1 MB of reason recorded with its first 1 KB, only the named relayer submitting, and rotating in its reserve |
| `MortiseQuantumCheck.t.sol` | The on-chain lock check: a vault born locked reported locked and a migrated one not, the lock's own modules and its timelock keeping it locked, a parent named while the sub-vault module is not installed ignored, and refusals for a tainted vault, a pending recovery (one approved through a guardian's unlocked window included), a parent named through a direct module call, a sub-vault guardian, an old validator, another executor, a Safe owner, another fallback handler, a parent, and a contract that only answers like a vault; guardians (mutual ones included) and sub-vaults followed |
| `MortiseGasTanks.t.sol` | Gas tanks: a root operation paid from the vault's own tank, also with paymaster-only mode and the timelock installed, and a hybrid-signed operation of a vault born locked; another vault's operation, a cost over the per-operation cap, a day over the daily cap and a new day starting from zero, yesterday's or tomorrow's day refused by the EntryPoint, a stale day, malformed paymaster data and a deploy refused; who may freeze, anyone while paused, a frozen tank paying only the way back and only within the caps, a lift refused while paused, a quantum recovery stopping the tank by itself until it is cancelled; withdrawals to the vault, to a registered address at once under the timelock, and to the vault or a change of caps only once scheduled; the pauser or a guardian emptying the tank into the vault, after which a key holder can spend nothing from it, and replacing the guardians paid while a quantum recovery is pending |
| `MortiseHalmos.t.sol` | 24 symbolic properties: settings isolation (open trading included), reinstall, family structure, adapter recipients, the validator and the calls it accepts, guardian recovery, the pause button, agent expiry, the timelock schedule |
| `MortiseHalmosVenues.t.sol` | 7 symbolic properties: an open floor waives only a rate missing in both directions, the deposit fee never above 50 bps, a raise only after 7 days and before it lapses, lowering at once, only the owner sets the fee, DCA runs only for its keeper and when due, using up one run each time |
| `MortiseHalmosSubVaults.t.sol` | 10 symbolic properties: a sub-vault never calling itself, Safe7579 or the module, one level only, no self or zero parent, only the parent runs a sub-vault, the timelock running a sub-vault call at once only when it returns funds or tightens, signature digests bound to their vault, no signature without a root, the signer never validating a user operation |
| `MortiseHalmosAutomation.t.sol` | 6 symbolic properties: a task runs only for its keeper and when due, using up one run each time, one task per group, an amount taken from the balance above the reserve and within the limit, two tasks never planning more than the balance or the limit between them, transfers only to listed recipients, bridges only on listed routes |
| `MortiseHalmosQuantum.t.sol` | 6 symbolic properties: a quantum key never accepted twice by a vault, reinstalls included, only the vault rotating its key, approved digests voided by an uninstall and never counted for another vault, a zero key refused at install and rotation, a root operation whose call type is neither single nor batch never validating, and the mark of a removed lock staying for good |
| `MortiseHalmosQuantumAgent.t.sol` | 1 symbolic property: a quantum agent refusing a signature of the wrong length without spending an index |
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
| `sdk/test/added.test.ts` | The adapters added after the first deployment: every encoder against its adapter's plan and every market id against its contract, the compound encoder, the pause guard with a watcher, and an x402 payment through the escrow settled by the official `@x402/evm` facilitator |
| `sdk/test/quantum.test.ts` | HSS signatures and phrase keys against the Python reference; the index store: no index twice, the 64-index lead, one contract per key, a crashed lock refused, a restore replacing only a record it starts past, rotation-only indices; a vault born locked running root operations checked by the deployed lock; calls the lock would refuse, that would taint the vault or remove the lock, and operations the vault cannot fund, never signed; the gas tank paying within its caps, frozen by a guardian and paying the way back, emptied and refilled; key rotation; restores numbered on chain; a quantum agent acting through its relayer, with an unfunded relayer and a stopped send costing no index; the migration of an ECDSA vault |
| `mcp/test/server.test.ts` | The server over stdio with the official MCP client: refused key files, root keys, guardian keys and parent root keys, tools inside the limits, RPC keys never shown, answers within the host's time limit, a sent transaction never reported as failed, the added adapters, an x402 payment through the escrow |
| `mcp/test/quantum.test.ts` | The server as a quantum agent: created on first start, acting through its relayer inside its limits, a refused call spending no index, refusing to start without the key's record unless restoring, a restore numbered on chain, a relayer key that is a root key refused |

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
  still hold. Open markets on Uniswap v4, PancakeSwap Infinity or Morpho Blue include pools and markets
  the agent may have created, so they are bounded only by the limits. Agents act until a time the owner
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
  at once and clear the thief's schedules until the guardians replace the key. Approvals the vault
  granted before the hook was installed stay usable, and so do message hashes approved before it through
  Safe's own approved-hash path; installing the hook does not revoke them.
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
  cancelling a recovery and replacing the guardians. Those calls need only the root key, so a stolen root key can
  keep spending up to the daily cap each day. `emptyTank` ends that: it freezes the tank and sends all of it back
  to the vault without needing gas from it. The pauser and the guardians can call it at any time, and anyone can
  while the vault is paused at the Gate or a quantum recovery is pending, so an owner without either pauses the
  vault, which runs at once (paid by the tank, or by another sponsor if the day's cap is used up), and then empties
  the tank from any wallet. Under the timelock, ETH sent back to the vault cannot pay gas again until the tank is
  refilled from outside, which anyone can do by sending it ETH. Whoever may empty the tank, the pauser, a guardian
  or anyone while the vault is halted, can stall the vault's operations this way, but the ETH only ever goes to the
  vault.
  For the same reason the tank cannot be the owner's only sponsor against a
  stolen root: the timelock's defence needs a sponsor that accepts operations the root key alone cannot authorize,
  or guardians. The Gate's pause and the ECDSA root's recoveries are stored where a paymaster without stake may not
  read them, which is why they reach the tank through a freeze. A tank does not pay for an operation that creates
  its vault.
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
  from a vault that lists it as a validator, so a sub-vault's agent cannot give the sub-vault one. The set is fixed
  for each lock deployment, so a later version of one of these modules is outside it. Guardians replace both keys at
  once: the new root they approve carries a new HSS key. ERC-1271 spends no one-time key: the lock's signer answers
  only for digests the vault approved on chain with `approveDigest` in a root operation, and every key change,
  uninstall or recovery voids them. Installed on a vault that already has a hook, the lock starts in paymaster-only
  mode. An existing vault moves to the lock in one root operation that installs it and uninstalls
  `MortiseRootValidator` and the old signer; every operation after that needs both signatures, but the check below
  cannot vouch for what its earlier ECDSA root did, so a vault created with the lock is the one reported locked.
- `MortiseQuantumAgent`: an agent that signs with HSS instead of ECDSA, for owners who want the same protection on
  an agent. The owner enables the agent contract in the Gate like any agent. Each Gate call it forwards needs an HSS
  signature over the chain id, the agent's address, a deadline, the gas the Gate call gets, the relayer allowed to
  send it and the call, with the same index rule and rotation reserve as the lock. A call that runs spends its index
  even when the Gate refuses it, so its signature can never run again; a signed call that never ran stays valid
  until its deadline, as long as no higher index ran and the key was not rotated. Only the first 1 KB of a refusal's
  reason is kept, so recording it always fits in a transaction. The Gate gets exactly the signed gas: a sender that
  gives less makes the whole call revert, and nothing is spent. Naming a relayer keeps the choice of when the call
  runs with that relayer, which must be an account no one else can make call the agent: an EOA, or a contract with
  its own access control. A call signed for any sender can be sent by whoever holds it at a moment the Gate refuses
  it, while its reentrancy lock is held or after a price moved, which spends its index. A key rotation has no
  deadline or relayer, so it is signed only to be sent at once. `MortiseQuantumAgentFactory` creates one at an
  address fixed by its key. Agents that keep ECDSA keys stay bounded by their limits as before.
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
  module created and its parent is locked. Registered withdrawal addresses of the timelock are not checked: the
  timelock cannot list them, and a withdrawal to them still needs both signatures.

  What the lock covers: every root operation and every ERC-1271 message of the vault, and through the check, its
  validators, modules and Safe layer. What it does not cover: Robinhood Chain itself, the tokens the vault holds and
  their issuers, bridges, the bundler or paymaster that carries the operation, and grants a root operation made and
  left in place: token approvals, Gate agents and modules (ECDSA agents stay bounded by their limits) and family
  links. Changing the keys does not undo those grants, so a vault taken over from someone else, or one whose two
  keys were both exposed, is best emptied into a new vault born locked: operations signed in advance can also
  outlast a key change. A guardian approval is not such a grant: while one stands the check reports the vault not
  locked; `setRootKey` cancels it and `setQuantumKey` keeps it. A guardian can approve again after each cancel and
  so keep the vault reported not locked; the remedy is to set the guardians again without it. To install the
  sub-vault module or the timelock on a locked vault, put the module's onUninstall right before its installModule in
  one batch that reverts as a whole (default mode, not try): on a vault where nothing was left the call does
  nothing, and an agent that called the module's onInstall first cannot make the install fail. To remove the
  timelock from a locked vault, schedule its uninstall through the vault rather than calling its onUninstall
  directly, which marks the vault. The Safe layer's sealed owner has no key at all; finding one for its address
  would take a search of about 2^80 steps even for a quantum computer. Use one HSS key for each vault and each agent
  on each chain, derived for it, and never the same key for a vault and an agent: each contract remembers its own
  indices, so a key shared between two of them could sign the same index twice. The signer keeps its own count of
  used indices and never takes it from the chain, since a signature sent but never included still shows its leaf.
  With the timelock on, cancelling a guardian recovery waits for the timelock's delay like any root change, so keep
  that delay shorter than the guardians' delay. Verifying uses the SHA-256 precompile at `0x02`, since no chain
  offers a post-quantum signature precompile yet; on Robinhood Chain the 5,076-byte signature also adds its share of
  the parent chain's data fee.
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
  after graduation and pays the vault. The Portal is an upgradeable contract run by the Flap team. The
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
  deposit and a deposit that expires is refunded to it. The SpokePool is an upgradeable proxy run by the
  Across team, and a deposit's quote time must be recent, so a bridge is prepared shortly before it runs.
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
  the pair must have a swap rate in the Gate, even with an open floor. The route is chosen off-chain, so the
  swap rate, not the route, bounds the price: an agent can trade at any price down to that rate. The market is
  the token pair in its direction.
- `SushiAdapter`: swaps through Sushi's RedSnwapper, the contract the Sushi Swap API routes through on
  Robinhood Chain, with calldata from that API. Only `snwap` is accepted, the output must go to the vault, the
  amount must be explicit, and the pair must have a swap rate in the Gate. The executor and the route are
  chosen off-chain, so, as with `OneInchAdapter`, the swap rate bounds the price. The market is the token pair
  in its direction.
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
  own. Borrowing needs the identity listed even with open markets, since anyone can hand the vault an
  identity, and the owner should list only identities the vault registered itself: a sponsor premium set
  before an identity was handed to the vault goes to that sponsor on every loan.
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
  out. Positions stay unstaked, so gauge rewards are not part of it. The market is the pool from the Aero CL
  factory.
- `LighterAdapter`: USDG margin for Lighter perps, held in the vault's own Lighter account. Deposits credit
  the account of the vault's address, withdrawals land in the vault's pending balance on Robinhood Chain and
  claims pay the vault; the agent can also cancel every open order. Trading happens on Lighter with the
  account's API keys, outside the Gate, and changing those keys needs the root. A deposit counts against the
  agent's USDG limit, which bounds what goes in per period, but trading can lose the whole balance built up on
  Lighter, so the root should withdraw profits regularly.
- `LayerZeroOftAdapter`: sends one OFT, fixed at deployment (one adapter per OFT), through LayerZero on a
  route the owner listed: destination, recipient, the lowest amount received per amount sent and the highest
  messaging fee. The fee is paid in ETH from the vault and any excess is refunded to it; no compose message
  and no extra options. The token and ETH both count against the agent's limits. The OFT's owner controls its
  peers, the same issuer trust the token already carries.
- `CcipAdapter`: sends a token through Chainlink CCIP to an EVM recipient on a route the owner listed:
  destination chain, recipient, token and highest fee. Token only, no message; the fee is paid in ETH from the
  vault and the vault is the sender of record. The owner should list only tokens whose pools burn and mint on
  both sides, since lock and release pools depend on liquidity at the destination. Chainlink runs the network
  and each token's pool owner configures its pool, the same trust the token already carries on CCIP.
- `MorphoBorrowAdapter`: borrows on Morpho Blue against collateral the vault supplies, under a loan-to-value
  ceiling the owner sets per market, below the market's own LLTV. The vault is always the borrower and the
  receiver, and no callback data is passed. A borrow or a collateral withdrawal ends with a check of the
  position after it ran, interest included, so it is refused above the ceiling. The market is the Morpho
  market together with its ceiling and must be listed even with open markets. A listed ceiling serves every
  agent and module allowed the adapter. Borrowing is not charged to limits, since the ceiling and the
  collateral bound the debt; repaying is charged to the loan token's limit. Unlisting a ceiling also stops
  agents and modules from repaying or withdrawing collateral under it, which the root can still do. A price
  move or interest can still take the position to the LLTV and liquidation, which the owner accepts by listing
  the market. Markets whose collateral and loan token are the same are not supported.
- `Erc8004Adapter`: gives the vault an ERC-8004 agent identity on the IdentityRegistry. It registers one,
  owned by the vault and with the vault as its agent wallet, and updates its URI and metadata. It never
  transfers or approves the identity or points its agent wallet elsewhere, and the registry refuses the
  reserved agentWallet metadata key. An allowed agent can register more identities and update any identity the
  vault owns. No token moves. The registry is an upgradeable contract run by its owner.
- `X402Adapter` and `MortiseX402Escrow`: x402 payments from the vault. An x402 payment is an EIP-3009
  `transferWithAuthorization` signed by the payer, and an agent cannot sign for the vault, so the agent funds
  the escrow with exactly the payment and the escrow stands as the payer: through ERC-1271 it approves only
  the transfer it recorded, to that payee, for that amount, before its deadline. The server sees the escrow as
  the payer. After its deadline, at most a day away, anyone can send a payment no server collected back to the
  vault that funded it. Each payee must be listed even with open markets, and the payment counts against the
  USDG limit when it is funded; a payment sent back does not restore the limit. Nonces are shared by everyone
  who uses the escrow, so an agent picks a random one.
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
  positions until the hour passes, so a position that must not wait gets its own keeper. The rise counts
  whatever reached the vault between the two triggers, so the module's limits should be sized to one round of
  fees.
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

Contracts Mortise builds on, all on Robinhood Chain mainnet. Safe7579 v2.0.0 is deployed by the Mortise
deployment script from its official release artifact, at its canonical address. WETH, the Flap Portal, the
Across SpokePool, Lista Lending, the Kaskad pool, Pendle's router and market factory, Lighter, the USDG OFT
and the ERC-8004 IdentityRegistry are upgradeable contracts run by their own teams.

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
| Uniswap v3 NonfungiblePositionManager | `0x73991a25c818bf1f1128DEAAb1492D45638De0D3` |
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

## Deployment

`script/MortiseDeploy.s.sol` deploys Safe7579 v2.0.0 first, then every Mortise contract, through the Safe
singleton factory (`0x914d7Fec6aaC8cd542e72Bca78B30650d45643d7`). Each address depends only on the code, its
constructor arguments and the salt, so it is the same whoever sends the transactions, and a run that stops
halfway can simply be repeated. The deposit router starts at a 10 bps fee with a $10,000 limit per vault.

Mortise is deployed on Robinhood Chain mainnet from commit `5fbb21f`, in blocks 127492191 to 127492427, the 21
contracts added since from commit `344a51c`, in blocks 128638726 to 128638841, the quantum lock contracts from
commit `538df70`, in blocks 129077011 to 129077031, and the gas tanks from commit `8136f96`, in block 129417642,
all by the same script. The source of every contract below,
Safe7579 included, is verified on [Sourcify](https://sourcify.dev), and the addresses are also in
[`deployments/4663.json`](deployments/4663.json). The deposit router's owner is
`0x7441f34bE1d3aCD537c62f8F1a524FF258147E32` and its fees go to `0x3c631944b878276B21971bDc6533511138dC3070`.

| Contract | Address |
|---|---|
| MortiseFactory | [`0xCbB00808600C62C008C9F6cd3b8A0b0a1374d3A8`](https://robinhoodchain.blockscout.com/address/0xCbB00808600C62C008C9F6cd3b8A0b0a1374d3A8) |
| MortiseSetup | [`0x0085085ce5771B03Fb0E9f4DbA802189cb9F9Dc5`](https://robinhoodchain.blockscout.com/address/0x0085085ce5771B03Fb0E9f4DbA802189cb9F9Dc5) |
| MortiseRootValidator | [`0xD10b7D017C00f078F4b39c348Ba50Af9422FC6cC`](https://robinhoodchain.blockscout.com/address/0xD10b7D017C00f078F4b39c348Ba50Af9422FC6cC) |
| MortiseGate | [`0x5713DF62cFa2dACe935fc207543817dd6348b567`](https://robinhoodchain.blockscout.com/address/0x5713DF62cFa2dACe935fc207543817dd6348b567) |
| MortiseTimelock | [`0x45d02022232D78AA78716B837DDD63fb57Af40Be`](https://robinhoodchain.blockscout.com/address/0x45d02022232D78AA78716B837DDD63fb57Af40Be) |
| MortiseSubVaults | [`0x7d42FD334B2e342234eb47c0Caf4b3012260F81b`](https://robinhoodchain.blockscout.com/address/0x7d42FD334B2e342234eb47c0Caf4b3012260F81b) |
| MortiseSigner | [`0x4b26cb1c6f31d1749F741cC7dF5e25B4CbfF827a`](https://robinhoodchain.blockscout.com/address/0x4b26cb1c6f31d1749F741cC7dF5e25B4CbfF827a) |
| MortiseDepositRouter | [`0x34f6Da2b9EE2e97d77b0320B05A1584804f4D89d`](https://robinhoodchain.blockscout.com/address/0x34f6Da2b9EE2e97d77b0320B05A1584804f4D89d) |
| UniswapV3Adapter | [`0x61DCf90FeE816EbD025766663cDF0598AE916f79`](https://robinhoodchain.blockscout.com/address/0x61DCf90FeE816EbD025766663cDF0598AE916f79) |
| UniswapV3LiquidityAdapter | [`0x6581543E5b0b42E3dD066e1eF6AF4C6a60309aF2`](https://robinhoodchain.blockscout.com/address/0x6581543E5b0b42E3dD066e1eF6AF4C6a60309aF2) |
| UniswapV4Adapter | [`0x0A2C90C1CF8a827515971d9913E988f716DF73f6`](https://robinhoodchain.blockscout.com/address/0x0A2C90C1CF8a827515971d9913E988f716DF73f6) |
| UniswapV4LiquidityAdapter | [`0x0Af90790a50295D396408a71F9cCC7b49bF4ec19`](https://robinhoodchain.blockscout.com/address/0x0Af90790a50295D396408a71F9cCC7b49bF4ec19) |
| PonsV2Adapter | [`0x16Cb81C4C61FA7064D7325B8fA344E45833A391D`](https://robinhoodchain.blockscout.com/address/0x16Cb81C4C61FA7064D7325B8fA344E45833A391D) |
| PonsV2Trader | [`0x86775d6Ce307aAc55a42eB86612FC2b3aB55677a`](https://robinhoodchain.blockscout.com/address/0x86775d6Ce307aAc55a42eB86612FC2b3aB55677a) |
| FlapAdapter | [`0x869bb75F26D03a4B23952f1A29960bE015eE2bDa`](https://robinhoodchain.blockscout.com/address/0x869bb75F26D03a4B23952f1A29960bE015eE2bDa) |
| MorphoBlueAdapter | [`0xA972dF5d1196f5a0247de2d81fDAf801796C1D16`](https://robinhoodchain.blockscout.com/address/0xA972dF5d1196f5a0247de2d81fDAf801796C1D16) |
| Erc4626Adapter | [`0xD4d2827b2a8580bd6DbF2F0Bdcce239F795aAa61`](https://robinhoodchain.blockscout.com/address/0xD4d2827b2a8580bd6DbF2F0Bdcce239F795aAa61) |
| TransferAdapter | [`0x9171159781C91133009EEfEb528397b256aEf347`](https://robinhoodchain.blockscout.com/address/0x9171159781C91133009EEfEb528397b256aEf347) |
| WethAdapter | [`0xcb7EE95d267676Cc875a64A293A353604d497F30`](https://robinhoodchain.blockscout.com/address/0xcb7EE95d267676Cc875a64A293A353604d497F30) |
| AcrossAdapter | [`0x3716d6CD2D06CEC9a1e9067eaEdD2D2F7467bD21`](https://robinhoodchain.blockscout.com/address/0x3716d6CD2D06CEC9a1e9067eaEdD2D2F7467bD21) |
| FamilyTransferAdapter | [`0x398f4003F11197d70744D14423114D81280B5042`](https://robinhoodchain.blockscout.com/address/0x398f4003F11197d70744D14423114D81280B5042) |
| DcaModule | [`0xC319309684725a0cF3F712F630A9e7c63ACE345a`](https://robinhoodchain.blockscout.com/address/0xC319309684725a0cF3F712F630A9e7c63ACE345a) |
| AutomationModule | [`0x2aFf436334EbcafA4233363fcAf95bFE63219d7d`](https://robinhoodchain.blockscout.com/address/0x2aFf436334EbcafA4233363fcAf95bFE63219d7d) |
| RebalanceModule | [`0xe6e501a2A6422587E8c81813B805D52B4b4fFc57`](https://robinhoodchain.blockscout.com/address/0xe6e501a2A6422587E8c81813B805D52B4b4fFc57) |
| UniswapV2Adapter | [`0x41D0Be363De3b05F4A3C94820B690b1851A8a1Ed`](https://robinhoodchain.blockscout.com/address/0x41D0Be363De3b05F4A3C94820B690b1851A8a1Ed) |
| PancakeV3Adapter | [`0xe35C76466C723C88E75B12469E813488065b6Eab`](https://robinhoodchain.blockscout.com/address/0xe35C76466C723C88E75B12469E813488065b6Eab) |
| PancakeInfinityAdapter | [`0x1e403cf84375845216EB8335C84724033FB4FE44`](https://robinhoodchain.blockscout.com/address/0x1e403cf84375845216EB8335C84724033FB4FE44) |
| AeroSlipstreamAdapter | [`0x8Ef073497C2782b31Bd691A8230FDcc6E9c1Aa0C`](https://robinhoodchain.blockscout.com/address/0x8Ef073497C2782b31Bd691A8230FDcc6E9c1Aa0C) |
| OneInchAdapter | [`0xBBf54683bEa7964D4F54F68e61F50053e4a348FF`](https://robinhoodchain.blockscout.com/address/0xBBf54683bEa7964D4F54F68e61F50053e4a348FF) |
| SushiAdapter | [`0xF03FDF71b37473865B7aee99ff1349458efE6bD1`](https://robinhoodchain.blockscout.com/address/0xF03FDF71b37473865B7aee99ff1349458efE6bD1) |
| ListaLendingAdapter | [`0x91880854d8738564FcC681E2A14CD9186e7a0508`](https://robinhoodchain.blockscout.com/address/0x91880854d8738564FcC681E2A14CD9186e7a0508) |
| AaveV3Adapter | [`0x3b1e415443ccBB11c5B0e64a71A33c6F3Ab70989`](https://robinhoodchain.blockscout.com/address/0x3b1e415443ccBB11c5B0e64a71A33c6F3Ab70989) |
| PriorsAdapter | [`0xc7FB4a6B54b3ba55E31A7F58bA5d45169B2A6Fe9`](https://robinhoodchain.blockscout.com/address/0xc7FB4a6B54b3ba55E31A7F58bA5d45169B2A6Fe9) |
| BeefyAdapter | [`0x61dB2eFA7561A9b99E3226d118b5Db9b7F63b92a`](https://robinhoodchain.blockscout.com/address/0x61dB2eFA7561A9b99E3226d118b5Db9b7F63b92a) |
| PendleAdapter | [`0xe7B2BbFc3b2d5eE81991043A1FE35B52D86Fa249`](https://robinhoodchain.blockscout.com/address/0xe7B2BbFc3b2d5eE81991043A1FE35B52D86Fa249) |
| AeroLiquidityAdapter | [`0x61DF34fE62a3276D819EA9D599479615b63a1DB0`](https://robinhoodchain.blockscout.com/address/0x61DF34fE62a3276D819EA9D599479615b63a1DB0) |
| LighterAdapter | [`0xEE4CBD35bA70cd69d71D3b130f142b1886f7F67a`](https://robinhoodchain.blockscout.com/address/0xEE4CBD35bA70cd69d71D3b130f142b1886f7F67a) |
| LayerZeroOftAdapter | [`0x61FE2335508cB2Cf818b173d6900bAE8cC720eAf`](https://robinhoodchain.blockscout.com/address/0x61FE2335508cB2Cf818b173d6900bAE8cC720eAf) |
| CcipAdapter | [`0xfA875b19C28d32eeebfc5cE2d33dF1Df634f06e9`](https://robinhoodchain.blockscout.com/address/0xfA875b19C28d32eeebfc5cE2d33dF1Df634f06e9) |
| MorphoBorrowAdapter | [`0xA89b35F26466d28D4270B728DA6B6643888707f0`](https://robinhoodchain.blockscout.com/address/0xA89b35F26466d28D4270B728DA6B6643888707f0) |
| Erc8004Adapter | [`0x40714A05fF27C0fF24106299b1b584BCaedAa76b`](https://robinhoodchain.blockscout.com/address/0x40714A05fF27C0fF24106299b1b584BCaedAa76b) |
| MortiseX402Escrow | [`0x0fCB7f2e7023e94eCD7c31D831b3f172931723e1`](https://robinhoodchain.blockscout.com/address/0x0fCB7f2e7023e94eCD7c31D831b3f172931723e1) |
| X402Adapter | [`0xa3e7A52413be4c050f9d613c00b614f5dc59cCEb`](https://robinhoodchain.blockscout.com/address/0xa3e7A52413be4c050f9d613c00b614f5dc59cCEb) |
| MortisePauseGuard | [`0x0a880ce9c5D521AC35Dd7215238a84EB715e8eb0`](https://robinhoodchain.blockscout.com/address/0x0a880ce9c5D521AC35Dd7215238a84EB715e8eb0) |
| CompoundModule | [`0xfd774AdE825d243B08b4e028B59216E39A0Cd4a0`](https://robinhoodchain.blockscout.com/address/0xfd774AdE825d243B08b4e028B59216E39A0Cd4a0) |
| MortiseQuantumLock | [`0x5fB0b325d51849ddDA549f4FE893581a30ce1664`](https://robinhoodchain.blockscout.com/address/0x5fB0b325d51849ddDA549f4FE893581a30ce1664) |
| MortiseSetup (quantum lock) | [`0xfB0135aD755F8b718317a05A31Efc127D07e45F5`](https://robinhoodchain.blockscout.com/address/0xfB0135aD755F8b718317a05A31Efc127D07e45F5) |
| MortiseFactory (quantum lock) | [`0xCca31967ae0cDe16543B7C7312EeD2BB5F56415A`](https://robinhoodchain.blockscout.com/address/0xCca31967ae0cDe16543B7C7312EeD2BB5F56415A) |
| MortiseSigner (quantum lock) | [`0x1ED337bf95b8DFCb6a9aFcC96a576e48A04cb592`](https://robinhoodchain.blockscout.com/address/0x1ED337bf95b8DFCb6a9aFcC96a576e48A04cb592) |
| MortiseTimelock (quantum lock) | [`0x033cb237C9884E61f8629Ec1CB20a53A4Bf51993`](https://robinhoodchain.blockscout.com/address/0x033cb237C9884E61f8629Ec1CB20a53A4Bf51993) |
| MortiseQuantumCheck | [`0x92d006B925556335FfF36A5169B254E8E8692941`](https://robinhoodchain.blockscout.com/address/0x92d006B925556335FfF36A5169B254E8E8692941) |
| MortiseQuantumAgentFactory | [`0x063fA59C6B6938d6e2Acf07BAED9c5D644A05131`](https://robinhoodchain.blockscout.com/address/0x063fA59C6B6938d6e2Acf07BAED9c5D644A05131) |
| MortiseGasTanks | [`0xDE7e58b3a3e28Cb52b89430a568E4f374DBF273A`](https://robinhoodchain.blockscout.com/address/0xDE7e58b3a3e28Cb52b89430a568E4f374DBF273A) |


Run again with the same router owner and fee recipient, the script deploys nothing; it skips every contract that
already exists:

```bash
MORTISE_ROUTER_OWNER=<owner> MORTISE_FEE_RECIPIENT=<recipient> \
  forge script script/MortiseDeploy.s.sol --rpc-url <rpc-url> --broadcast
```

## SDK and MCP

| Package | For |
|---|---|
| [`@mortiseagentvault/sdk`](sdk/README.md) | Owners and developers: user operations for the root (one key, several keys or a passkey), vault creation, the Gate, the timelock, sub-vaults, recovery and deposits; quantum-locked vaults with HSS signing from a backup phrase, gas tanks and quantum agents; agent actions and market ids for every adapter, x402 payments through the escrow, the circuit breaker and the compound module, simulation and execution |
| [`@mortiseagentvault/mcp`](mcp/README.md) | AI agents: an MCP server that reads the agent's limits and the vault, simulates actions and sends them through the Gate, and pays x402 resources from the vault, as an ECDSA agent or as a quantum agent |

```bash
npm install @mortiseagentvault/sdk viem
```

Both packages are published as bundles with no runtime dependencies. viem's own `ws` pin and how to
clear it in your project are covered in the [SDK README](sdk/README.md#install).

```json
{
  "mcpServers": {
    "mortise": {
      "command": "npx",
      "args": ["-y", "@mortiseagentvault/mcp"],
      "env": { "MORTISE_VAULT": "0xYourVault", "MORTISE_AGENT_KEY_FILE": "/path/to/agent.key" }
    }
  }
}
```

Root user operations go through an ERC-4337 bundler for EntryPoint v0.7 (Alchemy's serves Robinhood Chain)
or straight to the EntryPoint from an ordinary account. The packages were run on mainnet through Alchemy's
bundler before release: a vault created by its first user operation, an agent set up, wrapping and
unwrapping through the Gate from the MCP server, a deposit through the router and a withdrawal.

## Security

- No external audit yet. Treat the contracts as new code.
- To report a vulnerability, open a [private security advisory](https://github.com/mortiseagentvault/mortise/security/advisories/new) on this repository rather than a public issue.

## License

[MIT](LICENSE), except `lib/`, which keeps the licenses of its dependencies.
