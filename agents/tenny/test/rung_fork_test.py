#!/usr/bin/env python3
"""Fork test of Tenny's rung job: rungs.py against a local anvil fork of Robinhood Chain with the live ladder,
Gate, vault, lease and USDG. Nothing is sent to mainnet and no GPU is rented.

What it proves on real contracts: a rung is solved here, committed and revealed, and the ladder records it; the
vault funds a one-time payer key through the lease for the price Texel asked live, a facilitator collects that
payment and Texel's credits contract receives it; an uncollected payment comes back to the vault; the key is used
again once its payment is closed; and a second run the same day does nothing.

The payer key here is made for this run and thrown away, never the server's. A watcher reads every process's
command line throughout and fails the test if a secret shows up.

With the operator's keystore and an RPC env file (Tenny's server):
  rung_fork_test.py --rpc-env FILE --keystore K --password-file P --curves BellwetherCurves.sol --out DIR
Anywhere else, with keys made for the run:
  rung_fork_test.py --public https://rpc.mainnet.chain.robinhood.com --out DIR
"""
import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
PKG = os.path.dirname(HERE)
sys.path.insert(0, PKG)
sys.path.insert(0, HERE)

import abi  # noqa: E402
import chain  # noqa: E402
import common  # noqa: E402
from sender import Sender  # noqa: E402
import rungs  # noqa: E402
import x402pay  # noqa: E402
from fork_test import FAILS, free_port, proxy, watcher  # noqa: E402
import fork_test  # noqa: E402

# Addresses known to hold USDG on Robinhood Chain; the fork takes its test USDG from the first one that has enough.
USDG_HOLDERS = [
    "0x0F9Ca8534Fe3E2282d3E483861319381219445f0",  # Texel credits
    "0xf0cc2fe5a90a3bb784de818f6e2061fd99c236bf",  # Raeto payTo
    "0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168",  # USDG itself, if it holds any
]


def ok(cond, what):
    print(("ok   " if cond else "FAIL ") + what, flush=True)
    if not cond:
        FAILS.append(what)


# Texel's rate for an rtx-4090 read on 22 Dec 2026 (311500 raw units for 30 minutes), for the block this job
# buys, used only when Texel cannot be reached.
SKIPS = []
SAMPLE_OPTION = {"scheme": "exact", "network": "eip155:4663", "amount": "103833", "asset": x402pay.USDG,
                 "payTo": "0x0F9Ca8534Fe3E2282d3E483861319381219445f0", "maxTimeoutSeconds": 120,
                 "extra": {"name": "Global Dollar", "version": "1"}}


def live_402(cfg):
    """Texel's own 402 for the configured GPU, read without paying anything."""
    url = f"{cfg['texelApi'].rstrip('/')}/instances"
    work = tempfile.mkdtemp()
    subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "tenny-gate", "-f",
                    os.path.join(work, "k")], check=True)
    body = {"gpu": cfg["texelGpu"], "minutes": cfg["rungBlockMinutes"],
            "sshKey": open(os.path.join(work, "k.pub")).read().strip()}
    try:
        status, head, text = x402pay.request(url, "POST", body)
    except common.Stop as e:
        SKIPS.append(f"Texel's live price (not reachable from this machine: {e})")
        print("skip Texel cannot be reached from this machine; section C uses the rate read on 22 Dec")
        return SAMPLE_OPTION
    ok(status == 402, f"Texel answers 402 for {cfg['texelGpu']} ({status})")
    if status != 402:
        kept = {k: v for k, v in head.items() if k.lower() in ("server", "cf-ray", "cf-mitigated", "content-type")}
        print(f"     Texel's answer: headers {json.dumps(kept)} body {text.strip()[:300]!r}")
        return None
    option = x402pay.usdg_option(x402pay.required_of(head, text))
    value = int(option.get("amount") or option.get("maxAmountRequired"))
    ok(option["payTo"].lower() == cfg["x402Seller"].lower(),
       f"Texel asks to be paid at the listed seller {option['payTo']}")
    ok(value <= cfg["x402MaxPaymentUsdg"],
       f"{cfg['rungBlockMinutes']} minutes cost {value / 1e6:.4f} USDG, within the {cfg['x402MaxPaymentUsdg'] / 1e6} cap")
    return option


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--rpc-env")
    ap.add_argument("--public")
    ap.add_argument("--keystore")
    ap.add_argument("--password-file")
    ap.add_argument("--curves")
    ap.add_argument("--out", required=True)
    ap.add_argument("--only", choices=("all", "money"), default="all",
                    help="money: only Texel's live price and sections C, D, E and F")
    a = ap.parse_args()
    money_only = a.only == "money"
    cast = shutil.which("cast") or os.path.expanduser("~/.foundry/bin/cast")
    anvil = shutil.which("anvil") or os.path.expanduser("~/.foundry/bin/anvil")
    os.makedirs(a.out, exist_ok=True)
    secrets = []

    units = [sys.executable, "-I", os.path.join(HERE, "rung_units.py")] + ([a.curves] if a.curves else [])
    if money_only:
        print("skip the offline checks and sections A, B and G (--only money)")
    else:
        ok(subprocess.run(units).returncode == 0, "offline checks")

    base = json.load(open(os.path.join(PKG, "tenny.json")))
    option = live_402(base)

    if a.rpc_env:
        url = common.rpc_url({"rpcEnvFile": a.rpc_env, "rpcHost": base["rpcHost"]})
        secrets.append(("alchemy key", url.rsplit("/", 1)[-1]))
        upstream = proxy(url)
    else:
        upstream = a.public
    common.SECRETS.extend(s for _, s in secrets)

    if a.keystore:
        ks, pw = a.keystore, a.password_file
    else:
        ks, pw = os.path.join(a.out, "op.keystore.json"), os.path.join(a.out, "op.pass")
        if not os.path.exists(ks):
            subprocess.run([sys.executable, "-I", os.path.join(HERE, "newkey.py"), ks, pw], check=True)
    # The payer key of this run only: a signature made here must never be one the server's key could have made.
    pks, ppw = os.path.join(a.out, "payer.keystore.json"), os.path.join(a.out, "payer.pass")
    if not os.path.exists(pks):
        subprocess.run([sys.executable, "-I", os.path.join(HERE, "newkey.py"), pks, ppw], check=True)
    ok(os.path.abspath(pks) != os.path.abspath(base["x402Keystore"]), "the test signs with a throwaway payer key")
    secrets.append(("operator password", common.private_file(pw)))
    secrets.append(("payer password", common.private_file(ppw)))
    stop = threading.Event()
    threading.Thread(target=watcher, args=(secrets, stop), daemon=True).start()

    env = {"PATH": os.environ["PATH"], "HOME": os.environ.get("HOME", "/root")}
    op = subprocess.run([cast, "wallet", "address", "--keystore", ks, "--password-file", pw], capture_output=True,
                        text=True, env=env).stdout.strip()
    payer = subprocess.run([cast, "wallet", "address", "--keystore", pks, "--password-file", ppw],
                           capture_output=True, text=True, env=env).stdout.strip()
    ok(re.fullmatch(r"0x[0-9a-fA-F]{40}", op) is not None, f"the operator keystore opens to {op}")

    remote = chain.Rpc(upstream)
    fork_block = remote.head() - 5
    port = free_port()
    log = open(os.path.join(a.out, "anvil.log"), "w")
    av = subprocess.Popen([anvil, "--fork-url", upstream, "--fork-block-number", str(fork_block),
                           "--fork-chain-id", "31337", "--chain-id", "31337", "--block-time", "0.13",
                           "--port", str(port)], stdout=log, stderr=log)
    try:
        rpc = chain.Rpc(f"http://127.0.0.1:{port}")
        for _ in range(120):
            try:
                rpc.req("eth_chainId", [], tries=1)
                break
            except (common.Stop, OSError):
                time.sleep(1)
        print(f"fork of Robinhood Chain at block {fork_block}, anvil on port {port}")
        standin = open(os.path.join(HERE, "arbsys_standin.hex")).read().strip()
        rpc.req("anvil_setCode", ["0x0000000000000000000000000000000000000064", standin])
        for who in (op, payer):
            rpc.req("anvil_setBalance", [who, hex(10 ** 18)])
        time.sleep(2)

        cfg_path = os.path.join(a.out, "tenny.fork.json")
        state = os.path.join(a.out, "state")
        cfg = dict(base)
        cfg.update(chainId=31337, rpcUrl=f"http://127.0.0.1:{port}", keystore=ks, passwordFile=pw, operator=op,
                   stateDir=state, cast=cast, x402Keystore=pks, x402PasswordFile=ppw,
                   maxGasPriceWei=10 ** 12, maxUrgentGasPriceWei=10 ** 12, maxOperatorWeiPerDay=10 ** 18)
        json.dump(cfg, open(cfg_path, "w"), indent=1)
        os.environ["TENNY_CONFIG"] = cfg_path
        cfg = common.load_config()
        ch = chain.Chain(cfg, rpc)
        store = common.Store(state)
        sender = Sender(cfg, rpc, store, cfg["rpcUrl"])

        def run(cmd, extra=None):
            e = dict(os.environ, TENNY_CONFIG=cfg_path)
            e.update(extra or {})
            t0 = time.time()
            r = subprocess.run([sys.executable, "-I", os.path.join(PKG, "rungs.py"), cmd], env=e,
                               capture_output=True, text=True)
            out = r.stdout + r.stderr
            with open(os.path.join(a.out, "runs.log"), "a") as f:
                f.write(f"===== {cmd} {extra or ''} exit {r.returncode} in {time.time() - t0:.1f}s\n{out}\n")
            return r.returncode, out

        if not money_only:
            # The rungs this gate takes are read from the fork, because the live ladder moves on between runs.
            free = [i for i in range(1, cfg["rungCount"]) if rungs.rung_bits(i) <= cfg["rungCpuMaxBits"]
                    and not ch.rung(i)["k"]]
            if len(free) < 4:
                ok(False, f"the fork has only {len(free)} unfallen rungs this server can solve")
                free += [0] * 4
            r1, r2, r3, r4 = free[0], free[1], free[2], free[3]
            print(f"     unfallen rungs on this fork: {free}")
            # A: the job picks the smallest unfallen rung and solves it here.
            code, out = run("next")
            ok(code == 0 and f"rung {r1}: {rungs.rung_bits(r1)} bits" in out,
               f"A: the next rung is rung {r1}, {rungs.rung_bits(r1)} bits")
            code, out = run("solve")
            ok(code == 0, "A: solve exits 0")
            if code != 0:
                print(out[-1500:])
            got = ch.rung(r1)
            ok(bool(got["k"]), f"A: the ladder records rung {r1} as fallen (k {got['k']})")
            ok(got["recipient"].lower() == cfg["vault"].lower(), "A: the answer is recorded for Tenny's vault")
            ok(ch.u(cfg["ladder"], "highestFallenBits()")[0] >= rungs.rung_bits(r1),
               f"A: highestFallenBits is at least {rungs.rung_bits(r1)}")
            ok(ch.signal() == 0, "A: the Bellwether signal stays 0")
            ledger = [json.loads(x) for x in open(os.path.join(state, "gpu.jsonl"))]
            ok(ledger and ledger[-1]["rung"] == r1 and ledger[-1]["usdg"] == 0,
               "A: the run is recorded, costing no USDG")

            # B: a second run the same day does nothing; TENNY_RUNG_AGAIN takes the next rung.
            code, out = run("solve")
            ok(code == 0 and "already taken today" in out, "B: a second run the same day takes no rung")
            code, out = run("solve", {"TENNY_RUNG_AGAIN": "1"})
            ok(code == 0 and bool(ch.rung(r2)["k"]), f"B: the run after that takes rung {r2}")
            code, out = run("solve", {"TENNY_RUNG_AGAIN": "1", "TENNY_RUNG": str(r4)})
            ok(code == 0 and bool(ch.rung(r4)["k"]) and not ch.rung(r3)["k"],
               f"B: TENNY_RUNG takes rung {r4} and leaves rung {r3} alone")
            code, out = run("solve", {"TENNY_RUNG_AGAIN": "1", "TENNY_RUNG": str(r4)})
            ok(code != 0 and "already fallen" in out, "B: TENNY_RUNG refuses a rung that has fallen")
            code, out = run("solve", {"TENNY_RUNG_AGAIN": "1", "TENNY_RUNG": "12"})
            ok(code != 0 and "bits this job takes" in out, "B: TENNY_RUNG refuses a rung past the bit limit")

            # G: a run that stops between the commitment and the reveal picks the same pair up and finishes it.
            code, out = run("solve", {"TENNY_RUNG_AGAIN": "1", "TENNY_TEST_CRASH": f"after-commit:{r3}"})
            ok(code != 0 and not ch.rung(r3)["k"],
               f"G: a run that stops after the commitment leaves rung {r3} unfallen")
            saved = json.load(open(os.path.join(state, "state.json")))
            first = (saved.get("rungAnswer") or {}).get("salt")
            ok(saved.get("rungAnswer", {}).get("rung") == r3 and first, "G: the answer and its salt are kept")
            ok(saved.get("sends", {}).get(f"rung{r3}:commit:1", {}).get("status") == "0x1",
               "G: the commitment is on chain")
            code, out = run("solve", {"TENNY_RUNG_AGAIN": "1", "TENNY_RUNG": str(r3)})
            again = json.load(open(os.path.join(state, "state.json")))
            ok(code == 0 and bool(ch.rung(r3)["k"]), f"G: the next run reveals it and rung {r3} falls")
            ok(f"rung{r3}:commit:2" not in again.get("sends", {}),
               f"G: no second commitment was sent for rung {r3}")

        # C: the vault funds a payment for the price Texel asked live, and a facilitator collects it.
        lease_operator = abi.addr(ch.u(cfg["lease"], "OPERATOR()")[0])
        if lease_operator.lower() != op.lower():
            SKIPS.append(f"the whole money path (C, D, E): this run signs as {op} and the lease's operator is "
                         f"{lease_operator}, so it needs the server's own operator keystore")
            print(f"skip C, D and E: this run signs as {op}, and the lease's operator is {lease_operator}")
        elif option is None:
            ok(False, "C: no live price from Texel to pay")
        else:
            usdg = x402pay.USDG
            value = int(option.get("amount") or option.get("maxAmountRequired"))
            holder = None
            for h in USDG_HOLDERS:
                bal = abi.words(rpc.call(usdg, abi.calldata("balanceOf(address)", h)))[0]
                if bal >= 10 * value:
                    holder = h
                    break
            ok(holder is not None, f"C: a USDG holder on the fork can lend {10 * value / 1e6:.2f} USDG")
            rpc.req("anvil_impersonateAccount", [holder])
            rpc.req("anvil_setBalance", [holder, hex(10 ** 18)])
            tx = {"from": holder, "to": usdg,
                  "data": abi.calldata("transfer(address,uint256)", cfg["vault"], 10 * value)}
            rpc.req("eth_sendTransaction", [tx])
            time.sleep(1)
            vault_usdg = abi.words(rpc.call(usdg, abi.calldata("balanceOf(address)", cfg["vault"])))[0]
            ok(vault_usdg >= 10 * value, f"C: Tenny's vault holds {vault_usdg / 1e6:.2f} USDG on the fork")

            # The owner lists the seller, as on mainnet from the app: the vault itself calls the Gate.
            market = x402pay.payer_limit_market(cfg["x402Seller"], cfg["x402LimitUsdg"])
            rpc.req("anvil_impersonateAccount", [cfg["vault"]])
            rpc.req("anvil_setBalance", [cfg["vault"], hex(10 ** 18)])
            rpc.req("eth_sendTransaction", [{"from": cfg["vault"], "to": cfg["gate"],
                                             "data": abi.calldata("setMarket(address,bytes32,bool)",
                                                                    cfg["x402PayerAdapter"], market, 1)}])
            time.sleep(1)
            p = x402pay.Payer(cfg, rpc, store, sender, ch)
            ok(p.address().lower() == payer.lower(), f"C: the payer key is {payer}")
            ok(p.listed(cfg["x402Seller"], cfg["x402LimitUsdg"]), "C: the Gate shows the seller listed with its limit")
            separator = p.domain_separator()
            print(f"     USDG domain separator on the fork: {separator}")

            chain_now = int(rpc.block(rpc.head())["timestamp"], 16)
            t = x402pay.terms_of(option, chain_now, "0x" + os.urandom(32).hex())
            payment, receipt = p.fund(t, name="gate:pay1")
            ok(abi.words(rpc.call(usdg, abi.calldata("balanceOf(address)", payer)))[0] == value,
               f"C: the vault funded the payer key with exactly {value / 1e6:.4f} USDG")
            before = abi.words(rpc.call(usdg, abi.calldata("balanceOf(address)", cfg["x402Seller"])))[0]
            # A facilitator collects the payment, as Texel's does.
            sig = bytes.fromhex(payment["signature"][2:])
            data = "0x" + (abi.keccak(b"transferWithAuthorization(address,address,uint256,uint256,uint256,bytes32,bytes)")[:4]
                           + x402pay.b32(payment["payer"]) + x402pay.b32(payment["to"]) + x402pay.b32(payment["value"])
                           + x402pay.b32(payment["validAfter"]) + x402pay.b32(payment["validBefore"])
                           + bytes.fromhex(payment["nonce"][2:]) + x402pay.b32(0xE0) + x402pay.b32(len(sig)) + sig
                           + b"\x00" * (-len(sig) % 32)).hex()
            rpc.req("eth_sendTransaction", [{"from": holder, "to": usdg, "data": data}])
            time.sleep(1)
            after = abi.words(rpc.call(usdg, abi.calldata("balanceOf(address)", cfg["x402Seller"])))[0]
            ok(after - before == value, f"C: the seller received {value / 1e6:.4f} USDG")
            ok(p.used(payment["nonce"]), "C: USDG marks the authorization used")
            spend = [json.loads(x) for x in open(os.path.join(state, "spend.jsonl"))]
            ok(len(spend) == 1 and spend[0]["usdg"] == value and spend[0]["fundingTx"],
               "C: the payment is in the day's spend ledger the moment it is made")
            ok(rungs.spent_today(store) == value, "C: today's spend is read back from the ledger")
            was = p.c["gpuDailyUsdg"]
            p.c["gpuDailyUsdg"] = value  # the day's budget is now exactly what has already been paid
            try:
                p.fund(dict(t, nonce="0x" + os.urandom(32).hex()), name="gate:overbudget")
                ok(False, "C: a payment past the day's budget is refused")
            except common.Stop as e:
                ok("budget" in str(e), f"C: a payment past the day's budget is refused ({str(e)[:60]})")
            p.c["gpuDailyUsdg"] = was
            ok(p.balance() == 0, "C: the payer key holds nothing after the payment")
            ok(p.closed(), "C: the key may sign again once its payment is collected")

            # D: a payment the seller never collects comes back to the vault.
            t2 = x402pay.terms_of(option, int(rpc.block(rpc.head())["timestamp"], 16), "0x" + os.urandom(32).hex())
            p.fund(t2, name="gate:pay2")
            ok(p.balance() == value, "D: the key is funded for a payment the seller will not collect")
            try:
                p.refund()
                ok(False, "D: a refund while the payment can still be collected is refused")
            except common.Stop:
                ok(True, "D: a refund while the payment can still be collected is refused")
            rpc.req("evm_increaseTime", [int(t2["validBefore"] - int(rpc.block(rpc.head())["timestamp"], 16) + 60)])
            rpc.req("evm_mine", [])
            time.sleep(1)
            vault_before = abi.words(rpc.call(usdg, abi.calldata("balanceOf(address)", cfg["vault"])))[0]
            code, out = run("refund")
            ok(code == 0 and "refunded" in out, "D: the refund goes through once the payment has expired")
            vault_after = abi.words(rpc.call(usdg, abi.calldata("balanceOf(address)", cfg["vault"])))[0]
            ok(vault_after - vault_before == value, f"D: the vault has its {value / 1e6:.4f} USDG back")
            ok(p.balance() == 0, "D: the payer key holds nothing after the refund")

            # E: the job refuses what the owner did not list and what costs too much.
            try:
                p.fund(dict(t2, to="0x000000000000000000000000000000000000dEaD",
                            nonce="0x" + os.urandom(32).hex()), name="gate:pay3")
                ok(False, "E: a payee that is not the listed seller is refused")
            except common.Stop:
                ok(True, "E: a payee that is not the listed seller is refused")
            try:
                p.fund(dict(t2, nonce="0x" + os.urandom(32).hex()), max_value=value - 1, name="gate:pay4")
                ok(False, "E: a price above what the job may pay is refused")
            except common.Stop:
                ok(True, "E: a price above what the job may pay is refused")

        # F: no secret on any command line during the run.
        stop.set()
        time.sleep(0.1)
        ok(not fork_test.SEEN_SECRETS, f"F: no secret on a command line ({fork_test.SEEN_SECRETS[:3]})")
    finally:
        stop.set()
        av.terminate()
        try:
            av.wait(timeout=20)
        except subprocess.TimeoutExpired:
            av.kill()
    if FAILS:
        print(f"\n{len(FAILS)} FAILED: " + "; ".join(FAILS))
        sys.exit(1)
    if SKIPS:
        print("\nRUNG_FORK_TEST_PARTIAL, not proven here: " + "; ".join(SKIPS))
        sys.exit(2)
    print("\nRUNG_FORK_TEST_OK")


if __name__ == "__main__":
    main()
