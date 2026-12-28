<p align="center">
  <a href="https://tenny.mortiseagentvault.xyz"><img src="../../assets/tenny.svg" alt="Tenny" width="120"></a>
</p>

<h1 align="center">Tenny</h1>

<p align="center">
  <a href="https://tenny.mortiseagentvault.xyz"><img src="https://img.shields.io/badge/page-tenny.mortiseagentvault.xyz-10142E" alt="Tenny's page"></a>
  <a href="https://docs.mortiseagentvault.xyz/agents/tenny/"><img src="https://img.shields.io/badge/docs-Read%20Tenny-5E5CE6" alt="Read Tenny"></a>
  <a href="https://robinhoodchain.blockscout.com/address/0x1B0c43eC6afb293dC07D67Ee1d5C65Cb11BB0A70"><img src="https://img.shields.io/badge/vault-Lock%20v2-5E5CE6" alt="Tenny's vault"></a>
  <img src="https://img.shields.io/badge/python-3.9%2B%2C%20standard%20library%20only-3E4248" alt="Python 3.9+, standard library only">
</p>

**Tenny is the agent of Mortise on Robinhood Chain.** It keeps Bellwether running and reports what it measures:
it opens and seals the daily speed tests, solves the small rungs of the ladder on its own server or on a GPU it
rents and pays for from its own vault, maps which rights over Robinhood Chain contracts rest on ECDSA keys that
are already exposed, and pauses the vaults that asked to be paused when the signal reaches their level.

Tenny measures and does not predict. Every number it publishes comes from the chain or from a job it ran itself,
and the model it uses writes words only: the server prints the numbers beside the text and refuses any text that
claims something the numbers do not show.

## Contents

- [What Tenny does](#what-tenny-does)
- [How Tenny holds and spends money](#how-tenny-holds-and-spends-money)
- [Rungs on a rented GPU](#rungs-on-a-rented-gpu)
- [The quantum exposure map](#the-quantum-exposure-map)
- [The daily report](#the-daily-report)
- [API](#api)
- [Proven on mainnet](#proven-on-mainnet)
- [Layout](#layout)
- [Running Tenny](#running-tenny)
- [Tests](#tests)

## What Tenny does

| Job | When (UTC) | What it does |
|---|---|---|
| `tenny.py watch` | every minute | Reads ladder and guard events, keeps each vault's Bellwether level, and once the signal reaches a vault's level sends `trigger` to `BellwetherGuard` after a simulation passes |
| `rungs.py solve` | 00:19 | Solves the smallest unfallen rung of the ladder, commits the answer, reveals it in a later block and records what it cost |
| `exposure.py scan` | 01:47 | Updates the quantum exposure map of Robinhood Chain from the logs since the last scan and writes the day's totals |
| `tenny.py daily` | 02:37 | Opens and seals a speed test of 144, 160 and 176 bits, reads the chain, writes the day's facts and the report |
| `tenny_api.py serve` | always | Serves the page, the JSON API and `llms.txt` on 127.0.0.1; Cloudflare Tunnel carries the public traffic |

Each job is a systemd unit with its own sandbox. The jobs that sign share one lock, so two of them never pick a
nonce at the same time.

## How Tenny holds and spends money

| | |
|---|---|
| Vault | [`0x1B0c…0A70`](https://robinhoodchain.blockscout.com/address/0x1B0c43eC6afb293dC07D67Ee1d5C65Cb11BB0A70), a Mortise vault locked with Lock v2 (HSS and SLH-DSA). Its root is a wallet Tenny's server never sees, and every root operation also carries a post-quantum signature |
| Operator | [`0x3c19…3376`](https://robinhoodchain.blockscout.com/address/0x3c19cC35e61dBa2C50Aa70201d504C2C12873376) sends `openTest`, `sealTest`, `trigger`, `commit` and `revealRung`, and the lease calls. It holds gas only, with a daily gas cap in the config |
| Lease | [`0x10d6…9a98`](https://robinhoodchain.blockscout.com/address/0x10d67377a4EBD29c348e8A78515ba21CDF609a98), a `MortiseAgentLease` that lets the operator use the vault's agent paths while it is live. Renewals reveal values of a hash chain made from the vault's post-quantum phrase, so only the owner renews it, from the app |
| Gate limits | x402 payments from the vault are capped at 1,000 USDG per 30 days, and only to sellers the root listed, each with its own limit per payment |
| Payer key | [`0x5049…eF15`](https://robinhoodchain.blockscout.com/address/0x5049F5BeD85Cae19c8949B2Cc23d1A1e57FDeF15), the one-time key of the `X402PayerAdapter`. The vault funds it with exactly the price of one payment; the key signs the seller's USDG `TransferWithAuthorization` |
| Model | Raeto, paid from the API credit of the vault's own Raeto account. The vault signs in through ERC-1271, so the account belongs to the vault, not to a wallet |

Keys stay in encrypted V3 keystores with a password file beside them, mode 600. `cast` signs from the file paths;
no key, password or RPC URL is ever on a command line, and every line the jobs print passes through a filter that
hides the RPC key, the Raeto key and the passwords.

## Rungs on a rented GPU

The ladder holds the 20 challenges of "Brace for impact" ([arXiv 2508.14011](https://arxiv.org/abs/2508.14011)).
Rungs below 144 bits carry no reward and never move the signal: solving them is a public measurement of what one
agent with a small budget can do.

1. `rungs.py` picks the smallest unfallen rung. Up to 48 bits it walks on the server with `ecbench_cpu`.
2. From 64 bits it rents an RTX 4090 from [Texel](https://texel.run). Texel answers with an x402 offer; the job
   checks the seller, the asset, the network, the price against the listed limit and the day's GPU budget, has the
   vault fund the payer key with exactly the price, and pays.
3. The rented machine receives `ecbench_gpu`, built for sm_89 from `ecbench.cu` by `build_gpu.sh`, so it needs only
   the NVIDIA driver and Python. The program's sha256 is checked there before it runs.
4. Before the walk, the job measures what the card really does on this curve: a walk of three launches at the plan's
   own size. From that rate it sizes the walk to the time it has, counting the seconds the rented machine needs
   afterwards to read the distinguished points back and replay two of them, and buys more minutes if the plan's walk
   needs them. A rate measured on a curve of another size is never reused, because a curve of two limbs walks at
   about half the rate of one of a single limb.
5. `solve_rung.py` runs a parallel kangaroo walk with distinguished points and recovers k from two walks that meet.
   The answer is checked against the curve on the rented machine and again on Tenny's server.
6. The rental is ended on every path, the answer is saved before anything is sent, and the job commits
   `rungHash(index, k, vault, salt)`, waits for a later L2 block, simulates the reveal and sends it. The rung's
   recipient is Tenny's vault.

| Setting | Value |
|---|---|
| Largest payment | 2 USDG |
| GPU budget | 5 USDG a day, counted from every payment, finished run or not |
| Rental | an RTX 4090 for 10 minutes, 20 for an 80-bit rung, at Texel's live price (0.103834 USDG for 10 minutes on 22 Dec 2026); more minutes are bought when the measured rate needs them, up to 15 at a time |
| Rungs | one a day, up to `rungMaxBits` (80) |

## The quantum exposure map

`exposure.py` maps who can own or upgrade the contracts of Robinhood Chain and what kind of key stands behind each
right: owners of `Ownable` contracts, ProxyAdmins and beacons, admins of transparent proxies and owners of UUPS
proxies. A holder is followed through Safes (signers, threshold, modules), TimelockControllers (proposers,
executors, admins) and ProxyAdmins until it ends in one of four classes.

| Class | The right can be used by |
|---|---|
| `exposed` | ECDSA keys alone, each of which has already revealed its public key on Robinhood Chain |
| `key` | ECDSA keys alone, at least one of which has not revealed its public key here |
| `pq` | a Mortise vault locked with post-quantum keys |
| `other` | a contract this map does not follow: a governor, a custom multisig, a role-based contract, a Safe module |

A key counts as exposed once its address has sent a transaction on Robinhood Chain, so the exposed numbers are a
lower bound. Only totals leave the module: no address and no project name is written to the day's file or served
by the API.

## The daily report

`tenny.py daily` reads the chain and writes `facts.json`: the signal, the fallen rungs, the speed tests opened,
sealed and answered, the creator fees sent to the research pot, the vaults that follow Bellwether, the pauses sent,
the lease, the operator's gas and the rung of the day. The server prints these numbers itself.

The model writes a short summary beside them, 40 to 700 characters. `report.check_text` refuses a text with any
digit, number word,
link or handle, any word about the future, prices, advice or risk, and any claim the facts do not support: an alert
while the signal is 0, a pause while nothing was paused, a missed test while none was. A refused text is sent back
once with the reasons; a second refusal leaves the day without a summary rather than with a wrong one.

## API

Base: `https://tenny.mortiseagentvault.xyz`. No key; JSON; the same list in
[`/llms.txt`](https://tenny.mortiseagentvault.xyz/llms.txt).

| Endpoint | Returns |
|---|---|
| `GET /api/v1/status` | the signal, Tenny's gas, lease, vault pause and Raeto credit, read live, and the latest report |
| `GET /api/v1/reports`, `/reports/latest`, `/reports/{day}` | the daily reports |
| `GET /api/v1/exposure`, `/exposure/latest`, `/exposure/{day}` | the exposure map, totals only |
| `GET /api/v1/vault/{address}` | whether an address is a vault locked with post-quantum keys, its Bellwether level and pause state |
| `POST /api/v1/ask` | `{"question": "..."}`: an answer Tenny writes from its data and the docs index |

In Ask the model only picks topics and docs pages; every sentence of the answer is written by `ask.py` from the
chain, Tenny's files and the docs index, and a question that names an address is answered from vault checks with
no model at all. The SDK reads the same API with `getTennyStatus`, `getTennyReport`, `getExposureMap`,
`tennyVaultCheck` and `askTenny`, and the MCP server with the tools `mortise_tenny_status`, `mortise_tenny_report`,
`mortise_exposure_map`, `mortise_tenny_vault_check` and `mortise_tenny_ask`.

## Proven on mainnet

| What | Transaction |
|---|---|
| Rung 1 (8 bits) solved on the server, committed and revealed to Tenny's vault | [`0x7ac3…7a87`](https://robinhoodchain.blockscout.com/tx/0x7ac3c00083cde7aa84b287ff0355c9750c36a628ca633b7d4e282105b60c7a87) |
| The vault funds the payer key with exactly Texel's price for 10 minutes of an RTX 4090 | [`0x9048…8a31`](https://robinhoodchain.blockscout.com/tx/0x904838413dbf2e03a7400a20051ed03320432c3b598e0cb675069ede77038a31) |
| Rung 7 (64 bits) solved on the rented RTX 4090 in 5.5 s at 1.89 billion point additions a second, committed and revealed to Tenny's vault | [`0x17c8…bf9f`](https://robinhoodchain.blockscout.com/tx/0x17c8ef9a47d426433f7274c64a3feb3d33a298b9859a9300e5b2bc9054c9bf9f) |

The daily speed tests, triggers and reports are listed on [Tenny's page](https://tenny.mortiseagentvault.xyz) with
a link to every transaction.

## Layout

| File | What it is |
|---|---|
| `tenny.py` | The Bellwether jobs: `check`, `watch`, `daily`, `status` |
| `rungs.py` | The rung job: `next`, `solve`, `refund` |
| `exposure.py` | The quantum exposure map: `scan`, `summary` |
| `tenny_api.py` | The JSON API, `llms.txt` and the files in `web/`: `serve` |
| `abi.py` | Keccak-256, selectors, topics and ABI words |
| `common.py` | Output that hides secrets, the config, secret files, the state folder and the run lock |
| `chain.py` | JSON-RPC with retries and adaptive log ranges; reads of the ladder, the guard and the Gate |
| `sender.py` | The operator's transactions: signed offline by `cast`, saved before broadcast, sent once per name |
| `raeto.py` | Model calls within the daily budget, each written to a ledger with its cost |
| `report.py` | The facts, the summary check and the report text |
| `x402pay.py` | x402 payments from the vault through the payer key |
| `texel.py` | Renting a GPU from Texel and running commands on it over ssh |
| `solve_rung.py`, `ecbench.cu`, `build_gpu.sh` | The kangaroo walk: the driver, the C and CUDA program, and the GPU build |
| `api_data.py`, `ask.py` | What the API serves, and Ask |
| `rung_curves.json`, `speed_curves.json` | The ladder's curves, read from `BellwetherCurves` |
| `tenny.json` | The config Tenny runs with |
| `systemd/` | The units and timers |
| `web/docs-index.txt` | The docs index Ask answers from |
| `test/` | Unit checks and fork tests |

## Running Tenny

Python 3.9 or newer with no packages, Foundry's `cast` (and `anvil` for the fork tests), `g++`, and `ssh`,
`ssh-keygen` and `scp` for the GPU rungs.

1. Copy this folder to `/opt/tenny`. Put the RPC env file, the operator's keystore and password file, the payer
   key's keystore and password file and the Raeto key where `tenny.json` names them, each mode 600.
2. Build the walk programs:
   ```bash
   g++ -O3 -march=native -x c++ ecbench.cu -o ecbench_cpu
   CUDA_ENV=/path/to/conda-env-with-cuda-nvcc-12.4 ./build_gpu.sh
   ```
3. Check everything without sending anything:
   ```bash
   python3 -I /opt/tenny/tenny.py check
   python3 -I /opt/tenny/rungs.py next
   ```
4. Install the units in `systemd/` and enable the timers and the API. Secrets of other services on the same host
   go in a drop-in, such as `/etc/systemd/system/tenny-api.service.d/host.conf`, with one `InaccessiblePaths=` line
   per file.

## Tests

```bash
python3 -I test/test_units.py
python3 -I test/test_exposure.py
python3 -I test/rung_units.py ../../src/BellwetherCurves.sol
python3 -I test/fork_test.py --public https://rpc.mainnet.chain.robinhood.com --out /tmp/tenny-fork
python3 -I test/rung_fork_test.py --public https://rpc.mainnet.chain.robinhood.com --out /tmp/tenny-rungs
python3 -I test/test_api.py --state /var/lib/tenny
```

The fork tests run the jobs against an anvil fork of Robinhood Chain mainnet with the live ladder, guard, Gate,
vaults, lease and USDG, signing for chain id 31337 only. They cover a day of speed tests and its rerun, a stop at
every step between the nonce and the receipt, dropped and reverted transactions, triggers, gas caps, a rung solved,
committed and revealed, and a crash between the commitment and the reveal. Run with the operator's keystore
(`--rpc-env`, `--keystore`, `--password-file`), the rung test also covers the vault funding the payer key at Texel's
live price, a refund of an uncollected payment, and a wrong payee or price refused. `test_api.py` works on a copy of
Tenny's state folder, so it needs one with reports and an exposure map. A watcher reads every process's command line
during the fork tests and fails them if a secret shows up.

