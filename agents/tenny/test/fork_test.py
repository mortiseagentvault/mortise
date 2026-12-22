#!/usr/bin/env python3
"""Fork test of Tenny's Bellwether jobs: tenny.py runs against a local anvil fork of Robinhood Chain with the live ladder,
guard, Gate, PauseGuard, vaults and lease. Nothing is sent to mainnet.

The fork uses chain id 31337, so a transaction signed here cannot be replayed on Robinhood Chain (EIP-155). anvil
answers arbBlockNumber() at 0x64 but not arbBlockHash(), so 0x64 holds ArbSysForkStandIn (block number and the hash of
one of the last 256 blocks, as measured on mainnet 8 Dec 2026). The fork reaches Alchemy through a local proxy, so
the Alchemy key is never on a command line. A watcher reads every process's command line during the whole run and
fails the test if a secret shows up.

With the operator's keystore and an RPC env file (Tenny's server):
  fork_test.py --rpc-env FILE --keystore K --password-file P [--raeto-key F] [--curves BellwetherCurves.sol] --out DIR
Anywhere else, with a new operator key made for the run:
  fork_test.py --public https://rpc.mainnet.chain.robinhood.com --out DIR
"""
import argparse
import http.server
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import threading
import time
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
PKG = os.path.dirname(HERE)
sys.path.insert(0, PKG)
import chain  # noqa: E402
import common  # noqa: E402

TENNY_VAULT = "0x1b0c43ec6afb293dc07d67ee1d5c65cb11bb0a70"
FAILS = []
SEEN_SECRETS = []


def ok(cond, what):
    print(("ok   " if cond else "FAIL ") + what, flush=True)
    if not cond:
        FAILS.append(what)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def proxy(upstream):
    class H(http.server.BaseHTTPRequestHandler):
        def do_POST(self):
            body = self.rfile.read(int(self.headers.get("content-length", 0)))
            req = urllib.request.Request(upstream, body, {"content-type": "application/json", "user-agent": "tenny-fork/1"})
            try:
                with urllib.request.urlopen(req, timeout=60) as r:
                    data, code = r.read(), r.status
            except urllib.error.HTTPError as e:
                data, code = e.read(), e.code
            try:
                self.send_response(code)
                self.send_header("content-type", "application/json")
                self.send_header("content-length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
            except (BrokenPipeError, ConnectionResetError):
                pass  # anvil gave up on this request before the answer came back

        def log_message(self, *a):
            pass

    port = free_port()
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", port), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return f"http://127.0.0.1:{port}"


def watcher(secrets, stop):
    """Reads /proc/*/cmdline every 20 ms; records any secret it sees."""
    while not stop.is_set():
        for pid in os.listdir("/proc"):
            if not pid.isdigit():
                continue
            try:
                with open(f"/proc/{pid}/cmdline", "rb") as f:
                    cmd = f.read().decode(errors="replace")
            except OSError:
                continue
            for name, s in secrets:
                if s and s in cmd:
                    SEEN_SECRETS.append((name, pid))
        time.sleep(0.02)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--rpc-env")
    ap.add_argument("--public")
    ap.add_argument("--keystore")
    ap.add_argument("--password-file")
    ap.add_argument("--raeto-key")
    ap.add_argument("--curves")
    ap.add_argument("--out", required=True)
    a = ap.parse_args()
    cast = shutil.which("cast") or os.path.expanduser("~/.foundry/bin/cast")
    anvil = shutil.which("anvil") or os.path.expanduser("~/.foundry/bin/anvil")
    os.makedirs(a.out, exist_ok=True)
    secrets = []

    # Units first.
    units = [sys.executable, os.path.join(HERE, "test_units.py")] + ([a.curves] if a.curves else [])
    ok(subprocess.run(units).returncode == 0, "unit checks")

    if a.rpc_env:
        url = common.rpc_url({"rpcEnvFile": a.rpc_env, "rpcHost": "robinhood-mainnet.g.alchemy.com"})
        secrets.append(("alchemy key", url.rsplit("/", 1)[-1]))
        upstream = proxy(url)
    else:
        upstream = a.public
    common.SECRETS.extend(s for _, s in secrets)

    # Operator keystore: the real one when given, else a new one with the same scrypt settings.
    if a.keystore:
        ks, pw = a.keystore, a.password_file
    else:
        ks, pw = os.path.join(a.out, "op.keystore.json"), os.path.join(a.out, "op.pass")
        if not os.path.exists(ks):
            subprocess.run([sys.executable, "-I", os.path.join(HERE, "newkey.py"), ks, pw], check=True)
    secrets.append(("operator password", common.private_file(pw)))
    if a.raeto_key:
        secrets.append(("raeto key", common.private_file(a.raeto_key)))
    stop = threading.Event()
    threading.Thread(target=watcher, args=(secrets, stop), daemon=True).start()

    env = {"PATH": os.environ["PATH"], "HOME": os.environ.get("HOME", "/root")}
    op = subprocess.run([cast, "wallet", "address", "--keystore", ks, "--password-file", pw], capture_output=True,
                        text=True, env=env).stdout.strip()
    ok(re.fullmatch(r"0x[0-9a-fA-F]{40}", op) is not None, f"keystore opens to {op}")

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
        rpc.req("anvil_setBalance", [op, hex(10**18)])
        time.sleep(3)

        cfg_path = os.path.join(a.out, "tenny.fork.json")
        cfg = json.load(open(os.path.join(PKG, "tenny.json")))
        state = os.path.join(a.out, "state")
        cfg.update(chainId=31337, rpcUrl=f"http://127.0.0.1:{port}", keystore=ks, passwordFile=pw,
                   operator=op, stateDir=state, cast=cast, raetoKeyFile=a.raeto_key,
                   maxGasPriceWei=10**12, maxUrgentGasPriceWei=10**12, maxOperatorWeiPerDay=10**18)
        json.dump(cfg, open(cfg_path, "w"), indent=1)
        os.environ["TENNY_CONFIG"] = cfg_path
        cfg = common.load_config()
        ch = chain.Chain(cfg, rpc)

        def run(cmd, extra=None, expect=0):
            e = dict(os.environ, TENNY_CONFIG=cfg_path, TENNY_REPORT="0")
            e.update(extra or {})
            t0 = time.time()
            r = subprocess.run([sys.executable, os.path.join(PKG, "tenny.py"), cmd], env=e,
                               capture_output=True, text=True)
            out = r.stdout + r.stderr
            with open(os.path.join(a.out, "runs.log"), "a") as f:
                f.write(f"===== {cmd} {extra or ''} exit {r.returncode} in {time.time() - t0:.1f}s\n{out}\n")
            if expect is not None and r.returncode != expect:
                print(out[-2000:])
            return r.returncode, out

        def txs():
            p = os.path.join(state, "tx.jsonl")
            return [json.loads(x) for x in open(p)] if os.path.exists(p) else []

        def st():
            return json.load(open(os.path.join(state, "state.json")))

        count0 = ch.u(cfg["ladder"], "speedTestCount()")[0]

        # A: a day's speed tests (with a real Raeto report when --raeto-key is given).
        extra = {"TENNY_DAY": "fork-d1"}
        if a.raeto_key:
            extra.update(TENNY_REPORT="1", TENNY_REPORT_LABEL="TEST RUN ON A LOCAL FORK OF ROBINHOOD CHAIN, NOT "
                                                                "MAINNET. ")
        code, out = run("daily", extra)
        ok(code == 0, "A: daily on the fork exits 0")
        d1 = st()["days"]["fork-d1"]
        ok(all(d1[str(b)].get("sealedId") for b in (144, 160, 176)), "A: 144, 160 and 176-bit tests sealed")
        for b in (144, 160, 176):
            att = d1[str(b)]["attempts"][-1]
            t = ch.test(att["id"])
            ok(t["bits"] == b and t["sealSeq"] > 0 and str(t["qx"]) == att["qx"] and str(t["qy"]) == att["qy"],
               f"A: test {att['id']} ({b} bits) sealed on chain with the computed point")
        ok(ch.u(cfg["ladder"], "speedTestCount()")[0] == count0 + 3, "A: exactly 3 tests opened")
        ok(len(txs()) == 6, f"A: 6 transactions sent ({len(txs())})")
        facts = json.load(open(os.path.join(state, "reports", "fork-d1", "facts.json")))
        ok(len(facts["testsToday"]) == 3 and facts["bellwether"]["signal"] == 0, "A: facts list 3 tests, signal 0")
        if a.raeto_key:
            rows = [json.loads(x) for x in open(os.path.join(state, "raeto.jsonl"))]
            for r in rows:
                if r.get("requestedModel") != cfg["raetoModel"] or r.get("error"):
                    print(f"     Raeto row: asked {r.get('requestedModel')}, status {r['status']}, "
                          f"error {r.get('error')}")
            ok(len(rows) >= 1 and rows[0].get("requestedModel") == cfg["raetoModel"] and rows[0]["status"] == 200
               and isinstance(rows[0]["costUsd"], float) and not rows[0].get("error"),
               f"A: {cfg['raetoModel']} answered as {rows[0].get('model')}, x-raeto-cost {rows[0].get('costUsd')}")
            m = json.load(open(os.path.join(state, "reports", "fork-d1", "model.json")))
            ok(bool(m.get("text")), "A: the model's report passed the number and word checks")
            print("---- report.txt\n" + open(os.path.join(state, "reports", "fork-d1", "report.txt")).read())

        # B: the same day again sends nothing.
        n = len(txs())
        code, _ = run("daily", {"TENNY_DAY": "fork-d1"})
        ok(code == 0 and len(txs()) == n, "B: a rerun of the same day sends nothing")

        # C1: stopped after the nonce was saved, before signing: the rerun signs with the same nonce.
        c0 = ch.u(cfg["ladder"], "speedTestCount()")[0]
        code, _ = run("daily", {"TENNY_DAY": "fork-d2", "TENNY_TEST_CRASH": "after-nonce:open-fork-d2-144-1"},
                      expect=None)
        ok(code != 0 and ch.u(cfg["ladder"], "speedTestCount()")[0] == c0, "C1: stopped before signing, nothing sent")
        # C2: stopped after signing, before the broadcast: the rerun broadcasts the same bytes.
        code, _ = run("daily", {"TENNY_DAY": "fork-d2", "TENNY_TEST_CRASH": "after-sign:seal-fork-d2-144-1"},
                      expect=None)
        h = st()["sends"]["seal-fork-d2-144-1"]["hash"]
        ok(code != 0 and rpc.receipt(h) is None, "C2: stopped after signing the seal, not broadcast")
        code, _ = run("daily", {"TENNY_DAY": "fork-d2"})
        ok(code == 0 and ch.u(cfg["ladder"], "speedTestCount()")[0] == c0 + 3 and rpc.receipt(h) is not None
           and st()["days"]["fork-d2"]["144"]["sealedId"], "C2: the rerun sent the saved seal; 3 opens, all sealed")
        # C3: a signed open whose nonce another transaction takes is recorded as dropped and a new attempt follows.
        c0 = ch.u(cfg["ladder"], "speedTestCount()")[0]
        code, _ = run("daily", {"TENNY_DAY": "fork-d7", "TENNY_TEST_CRASH": "after-sign:open-fork-d7-144-1"},
                      expect=None)
        n7 = st()["sends"]["open-fork-d7-144-1"]["nonce"]
        subprocess.run([cast, "send", "--nonce", str(n7), "--keystore", ks, "--password-file", pw, "--chain", "31337",
                        op, "--value", "0"], env=dict(env, ETH_RPC_URL=f"http://127.0.0.1:{port}"),
                       capture_output=True, text=True, check=True)
        code, _ = run("daily", {"TENNY_DAY": "fork-d7"})
        a7 = st()["days"]["fork-d7"]["144"]["attempts"]
        ok(code == 0 and st()["sends"]["open-fork-d7-144-1"]["status"] == "dropped"
           and [x.get("status") for x in a7] == ["reverted", "sealed"]
           and ch.u(cfg["ladder"], "speedTestCount()")[0] == c0 + 3,
           f"C3: dropped open recorded, second attempt sealed ({[x.get('status') for x in a7]})")

        # D2: a seal the contract would refuse as Expired (margin set past the window) becomes a missed attempt.
        c0 = ch.u(cfg["ladder"], "speedTestCount()")[0]
        cfg2 = json.load(open(cfg_path))
        cfg2["sealMarginBlocks"] = 400
        json.dump(cfg2, open(cfg_path, "w"), indent=1)
        code, _ = run("daily", {"TENNY_DAY": "fork-d8", "TENNY_TEST_CRASH": "after-open:144"}, expect=None)
        t_mine = time.time()
        rpc.req("anvil_mine", [hex(300)], tries=1, timeout=900)  # a retry would mine another 300 blocks
        print(f"     mined 300 blocks in {time.time() - t_mine:.1f} s", flush=True)
        code, _ = run("daily", {"TENNY_DAY": "fork-d8"})
        a8 = st()["days"]["fork-d8"]["144"]["attempts"]
        ok(code == 0 and [x.get("status") for x in a8] == ["missed", "sealed"],
           f"D2: Expired in the simulation became 'missed', then sealed ({[x.get('status') for x in a8]})")
        cfg2["sealMarginBlocks"] = 100
        json.dump(cfg2, open(cfg_path, "w"), indent=1)

        # D: a test left past its seal window is recorded as missed and a second attempt is sealed.
        c0 = ch.u(cfg["ladder"], "speedTestCount()")[0]
        code, _ = run("daily", {"TENNY_DAY": "fork-d3", "TENNY_TEST_CRASH": "after-open:144"}, expect=None)
        ok(code != 0, "D: the run stopped right after opening the 144-bit test")
        t_mine = time.time()
        rpc.req("anvil_mine", [hex(300)], tries=1, timeout=900)  # a retry would mine another 300 blocks
        print(f"     mined 300 blocks in {time.time() - t_mine:.1f} s", flush=True)
        code, _ = run("daily", {"TENNY_DAY": "fork-d3"})
        a144 = st()["days"]["fork-d3"]["144"]["attempts"]
        ok(code == 0 and [x.get("status") for x in a144] == ["missed", "sealed"],
           f"D: attempts {[x.get('status') for x in a144]} == missed, sealed")
        ok(ch.u(cfg["ladder"], "speedTestCount()")[0] == c0 + 4, "D: 4 opens on that day (one missed)")

        # E: watch with signal 0 reads every opted-in vault and sends nothing.
        n = len(txs())
        code, _ = run("watch")
        levels = st().get("levels", {})
        ok(code == 0 and levels.get(TENNY_VAULT) == 2, f"E: watch found Tenny's vault at level 2 ({levels})")
        ok(len(txs()) == n, "E: signal 0, nothing sent")

        # F: with the ladder's speed level set to 2 on the fork, watch pauses every vault at level 2, once.
        rpc.req("anvil_setStorageAt", [cfg["ladder"], hex(6), "0x" + format(2, "064x")])
        time.sleep(2)
        ok(ch.signal() == 2, "F: signal reads 2 on the fork")
        want = sorted(v for v, l in levels.items() if l and l <= 2)
        code, _ = run("watch")
        paused = {v: bool(ch.u(cfg["gate"], "isPaused(address)", v)[0]) for v in want}
        ok(code == 0 and all(paused.values()), f"F: every vault at level 1-2 paused through the live guard {paused}")
        n = len(txs())
        code, _ = run("watch")
        ok(code == 0 and len(txs()) == n, "F: a second watch sends nothing")

        # G: with Tenny's vault paused, the daily report makes no Raeto call.
        raeto_rows = len(open(os.path.join(state, "raeto.jsonl")).readlines()) if os.path.exists(
            os.path.join(state, "raeto.jsonl")) else 0
        code, _ = run("daily", {"TENNY_DAY": "fork-d4", "TENNY_REPORT": "1"})
        f4 = json.load(open(os.path.join(state, "reports", "fork-d4", "facts.json")))
        m4 = json.load(open(os.path.join(state, "reports", "fork-d4", "model.json")))
        rows_after = len(open(os.path.join(state, "raeto.jsonl")).readlines()) if os.path.exists(
            os.path.join(state, "raeto.jsonl")) else 0
        ok(code == 0 and f4["vaultPaused"] and m4.get("skipped") == "vault paused" and rows_after == raeto_rows,
           "G: vault paused, no Raeto call, warning written")

        # H: five days before the lease ends, the report warns.
        until = ch.u(cfg["lease"], "leaseUntil()")[0]
        blk = rpc.block("latest")
        rpc.req("evm_increaseTime", [until - int(blk["timestamp"], 16) - 3 * 86400])
        time.sleep(3)
        code, _ = run("daily", {"TENNY_DAY": "fork-d5"})
        f5 = json.load(open(os.path.join(state, "reports", "fork-d5", "facts.json")))
        ok(code == 0 and any("lease ends" in w for w in f5["warnings"]), f"H: lease warning {f5['warnings']}")

        # I: a gas price above the cap stops before any transaction.
        n = len(txs())
        cfg2 = json.load(open(cfg_path))
        cfg2["maxGasPriceWei"] = 1
        json.dump(cfg2, open(cfg_path, "w"), indent=1)
        code, out = run("daily", {"TENNY_DAY": "fork-d6"}, expect=None)
        ok(code != 0 and len(txs()) == n and "above the cap" in out, "I: gas price above the cap, nothing sent, exit 1")
        cfg2["maxGasPriceWei"] = 10**12
        json.dump(cfg2, open(cfg_path, "w"), indent=1)

        # Check: needs the real operator for the lease wiring.
        if a.keystore:
            code, out = run("check")
            ok(code == 0, "check passes on the fork: " + out.strip().splitlines()[-1] if out.strip() else "")

        times = [x for x in open(os.path.join(a.out, "runs.log")).read().splitlines() if x.startswith("=====")]
        print("\n".join(times))
    finally:
        stop.set()
        av.terminate()
        av.wait(10)
    ok(not SEEN_SECRETS, f"no secret on any command line during the run ({len(SEEN_SECRETS)} sightings)")
    print("FORK_TEST_OK" if not FAILS else f"FORK_TEST_FAILED: {len(FAILS)}: " + "; ".join(FAILS))
    sys.exit(1 if FAILS else 0)


if __name__ == "__main__":
    main()
