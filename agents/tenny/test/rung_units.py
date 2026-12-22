#!/usr/bin/env python3
"""Offline checks of the rung job: encodings against vectors from the Mortise SDK (viem), the rung curves against
the contract source, the solver on the rungs this server takes, and the parsing of a seller's answers.

usage: rung_units.py [path/to/BellwetherCurves.sol]
"""
import json
import os
import subprocess
import sys
import time
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
PKG = os.path.dirname(HERE)
sys.path.insert(0, PKG)

import rungs  # noqa: E402
import x402pay as X  # noqa: E402
from texel import ssh_target  # noqa: E402

FAILS = []

# Encoded by viem in the Mortise SDK on 22 Dec 2026 for the values below; the Python here must match byte for byte.
VEC_PAYMENT = {"payer": "0x1111111111111111111111111111111111111111",
               "to": "0x0F9Ca8534Fe3E2282d3E483861319381219445f0", "value": 311500, "limit": 2000000,
               "validAfter": 1766000000, "validBefore": 1766000240,
               "nonce": "0x2222222222222222222222222222222222222222222222222222222222222222",
               "signature": "0x" + "ab" * 65}
VEC_ACTION = (
    "00000000000000000000000011111111111111111111111111111111111111110000000000000000000000000f9ca8534fe3e2282d3e48"
    "3861319381219445f0000000000000000000000000000000000000000000000000000000000004c0cc0000000000000000000000000000"
    "0000000000000000000000000000001e848000000000000000000000000000000000000000000000000000000000694305800000000000"
    "00000000000000000000000000000000000000000000006943067022222222222222222222222222222222222222222222222222222222"
    "22222222000000000000000000000000000000000000000000000000000000000000010000000000000000000000000000000000000000"
    "00000000000000000000000041abababababababababababababababababababababababababababababababababababababababababab"
    "ababababababababababababababababababababababab00000000000000000000000000000000000000000000000000000000000000")
VEC_EXECUTE = (
    "0xbaae8abf0000000000000000000000000000000000000000000000000000000000000020000000000000000000000000000000000000"
    "00000000000000000000000000010000000000000000000000000000000000000000000000000000000000000020000000000000000000"
    "0000005560b2792462523aa8574e896437da5ebed20a1c0000000000000000000000000000000000000000000000000000000000000040"
    "00000000000000000000000000000000000000000000000000000000000001800000000000000000000000001111111111111111111111"
    "1111111111111111110000000000000000000000000f9ca8534fe3e2282d3e483861319381219445f00000000000000000000000000000"
    "00000000000000000000000000000004c0cc00000000000000000000000000000000000000000000000000000000001e84800000000000"
    "00000000000000000000000000000000000000000000006943058000000000000000000000000000000000000000000000000000000000"
    "69430670222222222222222222222222222222222222222222222222222222222222222200000000000000000000000000000000000000"
    "000000000000000000000001000000000000000000000000000000000000000000000000000000000000000041abababababababababab"
    "ababababababababababababababababababababababababababababababababababababababababababababababababababababababab"
    "00000000000000000000000000000000000000000000000000000000000000")
VEC_TYPEHASH = "0x7c7c6cdb67a18743f49ec6fa9b35f50d52ed05cbed4cc592e13b44501c1a2267"
X402_PAYER_ADAPTER = "0x5560b2792462523aa8574E896437Da5EbEd20A1C"


def ok(cond, what):
    print(("ok   " if cond else "FAIL ") + what, flush=True)
    if not cond:
        FAILS.append(what)


def check_isolated_import():
    """Every unit runs the job as `python3 -I`, which leaves the script's folder off sys.path."""
    r = subprocess.run([sys.executable, "-I", os.path.join(PKG, "rungs.py")], capture_output=True, text=True,
                       cwd="/")
    ok("rungs.py next" in (r.stdout + r.stderr) and "ModuleNotFoundError" not in r.stderr,
       "the job's modules load under python3 -I, as the systemd units run it")
    r = subprocess.run([sys.executable, "-I", os.path.join(PKG, "solve_rung.py")], capture_output=True, text=True,
                       cwd="/")
    ok("ModuleNotFoundError" not in r.stderr, "the solver loads under python3 -I")


def check_encodings():
    action = X.encode_payer_action(VEC_PAYMENT)
    ok(action.hex() == VEC_ACTION.replace("\n", ""), "the payer action matches the SDK's encoding")
    ok(X.encode_execute([(X402_PAYER_ADAPTER, action)]) == VEC_EXECUTE, "lease execute matches the SDK's encoding")
    ok("0x" + X.TRANSFER_WITH_AUTHORIZATION_TYPEHASH.hex() == VEC_TYPEHASH, "the EIP-3009 typehash matches")
    market = X.payer_limit_market("0x0F9Ca8534Fe3E2282d3E483861319381219445f0", 2000000)
    ok(market == (2000000 << 160) | 0x0F9Ca8534Fe3E2282d3E483861319381219445f0, "the payer limit market is the SDK's")


def check_curves(source):
    """The shipped rung curves against the ladder's own library source on this machine."""
    shipped = json.load(open(os.path.join(PKG, "rung_curves.json")))
    if not source or not os.path.exists(source):
        ok(False, f"the contract source {source} is missing")
        return
    out = subprocess.run([sys.executable, "-I", os.path.join(HERE, "gen_rungs.py"), source,
                          os.path.join(tempfile.mkdtemp(), "rung_curves.json")], capture_output=True, text=True)
    if out.returncode != 0:
        ok(False, f"the rung curves could not be read from the source: {out.stderr.strip()[-200:]}")
        return
    made = json.loads(out.stdout)
    ok(made["rungs"] == shipped["rungs"], "the shipped rung curves are the source's, every rung checked on the curve")
    ok(made["sourceSha256"] == shipped["sourceSha256"],
       f"the source is the one the curves came from ({shipped['sourceSha256'][:16]})")


def check_solver():
    """Every rung this server solves itself, with the walk plans the job uses."""
    cfg = json.load(open(os.path.join(PKG, "tenny.json")))
    work = tempfile.mkdtemp()
    for index in range(1, cfg["rungCount"]):
        bits = rungs.rung_bits(index)
        if bits > cfg["rungCpuMaxBits"]:
            break
        plan = rungs.walk_plan(cfg, bits)
        params = {"program": [os.path.join(PKG, "ecbench_cpu"), "cpu"], "walkers": plan["walkers"],
                  "steps": plan["steps"], "dpBits": plan["dpBits"], "tries": plan.get("tries", 6), "work": work}
        path = os.path.join(work, f"plan{index}.json")
        json.dump(params, open(path, "w"))
        out = os.path.join(work, f"k{index}.json")
        r = subprocess.run([sys.executable, os.path.join(PKG, "solve_rung.py"), str(index), path, "--out", out],
                           capture_output=True, text=True, timeout=plan.get("timeout", 1800))
        found = r.returncode == 0 and os.path.exists(out)
        secs = json.load(open(out))["seconds"] if found else None
        ok(found, f"rung {index} ({bits} bits) solved here" + (f" in {secs} s" if found else ""))


def check_ssh_shapes():
    cases = [
        ({"host": "1.2.3.4", "port": 2222, "user": "root"}, ("1.2.3.4", 2222, "root")),
        ({"command": "ssh -p 2200 ubuntu@gpu7.texel.run"}, ("gpu7.texel.run", 2200, "ubuntu")),
        ("ssh root@10.0.0.9 -p 22", ("10.0.0.9", 22, "root")),
        ("ssh -i key -p2022 user@host.example.com", ("host.example.com", 2022, "user")),
    ]
    for value, want in cases:
        try:
            got = ssh_target(value)
        except Exception as e:  # noqa: BLE001
            got = str(e)
        ok(got == want, f"ssh details read as {want} from {json.dumps(value)[:60]}")
    try:
        ssh_target({"note": "later"})
        ok(False, "an ssh shape this code does not know is refused")
    except Exception:
        ok(True, "an ssh shape this code does not know is refused")


def check_terms():
    option = {"scheme": "exact", "network": "eip155:4663", "amount": "311500", "asset": X.USDG,
              "payTo": "0x0F9Ca8534Fe3E2282d3E483861319381219445f0", "maxTimeoutSeconds": 120,
              "extra": {"name": "Global Dollar", "version": "1"}}
    now = int(time.time())
    t = X.terms_of(option, now, "0x" + "11" * 32)
    ok(t["value"] == 311500 and t["to"].lower() == option["payTo"].lower(), "the terms carry the seller's price")
    ok(t["validBefore"] - now == 120, "the payment is open the 120 s Texel asks")
    ok(t["validAfter"] == now - 600, "validAfter is ten minutes back")
    try:
        X.usdg_option({"accepts": [dict(option, network="eip155:1")]})
        ok(False, "a seller on another chain is refused")
    except Exception:
        ok(True, "a seller on another chain is refused")
    try:
        X.terms_of(dict(option, amount="0"), now, "0x" + "11" * 32)
        ok(False, "a requirement with no amount is refused")
    except Exception:
        ok(True, "a requirement with no amount is refused")


class FakeTexel:
    """Texel's add_minutes, without a seller or a payment."""

    def __init__(self, fail=False):
        self.asked, self.fail = [], fail

    def add_minutes(self, instance_id, minutes, max_value=None):
        self.asked.append((minutes, max_value))
        if self.fail:
            raise rungs.Stop("the payer key's last payment can still be collected")
        return {"payment": {"value": minutes * 10383}, "fundingTx": "0xfeed"}

    def get(self, instance_id):
        return {"id": instance_id, "status": "running"}


class FakeStore:
    def __init__(self, spent_today=0):
        self.spent = spent_today

    def lines(self, name):
        return [{"day": rungs.utc_day(), "usdg": self.spent}] if self.spent else []


CFG = {"usdgPerGpuMinute": 10383, "x402MaxPaymentUsdg": 2000000, "gpuDailyUsdg": 5000000,
       "rungRateSafety": 0.9, "rungReplaySeconds": 12.0, "rungRecoverSeconds": 30, "rungExtraMinutesMax": 15}
PLAN80 = {"walkers": 262144, "steps": 7400000, "dpBits": 21, "stepsPerLaunch": 1024, "tries": 4, "minutes": 20}
RATE = 1.89e9  # measured on a rented RTX 4090 on 22 Dec 2026


def walk_fits(cfg, plan, rate, steps, have):
    """The walk really fits: its GPU time and the answer recovery after it are both inside the time paid for."""
    gpu = plan["walkers"] * steps / (rate * cfg["rungRateSafety"])
    return gpu + steps * cfg["rungReplaySeconds"] / 1e6 + cfg["rungRecoverSeconds"] <= have


def check_timing():
    """The walk is timed from the rate the card really showed, and leaves time to read the answer back."""
    full = rungs.fit_walk(CFG, PLAN80, RATE, 10 ** 9)[2]
    ok(1200 < full < 1400, f"the plan's own 80-bit walk needs {full:.0f} s at the measured rate, not the 1020 s set")

    steps, tries, secs = rungs.fit_walk(CFG, PLAN80, RATE, 1800)
    ok(steps == PLAN80["steps"] and tries == 1 and walk_fits(CFG, PLAN80, RATE, steps, 1800),
       "a long enough rental keeps the plan's steps and takes one walk")

    for have in (600, 870, 930, 990, 1200):
        steps, tries, secs = rungs.fit_walk(CFG, PLAN80, RATE, have)
        ok(steps <= PLAN80["steps"] and steps % 1024 == 0 and steps >= 1024 and tries >= 1
           and walk_fits(CFG, PLAN80, RATE, steps, have) and secs <= have,
           f"with {have} s paid for, {steps} steps and {tries} walk(s) fit, recovery included")

    steps, tries, _ = rungs.fit_walk(CFG, dict(PLAN80, steps=200704), RATE, 1800)
    ok(steps == 200704 and tries == 4, "a small walk takes every try the plan allows")

    t = FakeTexel()
    more, usdg, tx = rungs.buy_minutes(CFG, PLAN80, RATE, 990, "i", t, FakeStore(), [])
    ok(t.asked == [(more, more * 10383 + 10383)] and more == 5 and usdg == more * 10383 and tx == "0xfeed"
       and walk_fits(CFG, PLAN80, RATE, PLAN80["steps"], 990 + more * 60),
       f"a short rental buys the {more} minutes the plan's walk needs, at the price those minutes cost")

    t = FakeTexel()
    more, usdg, tx = rungs.buy_minutes(CFG, PLAN80, RATE, 990, "i", t, FakeStore(spent_today=4990000), [])
    ok(more == 0 and usdg == 0 and tx is None and t.asked == [], "with the daily budget spent, no minutes are bought")

    t = FakeTexel()
    more, _, _ = rungs.buy_minutes(CFG, PLAN80, 1.0e8, 600, "i", t, FakeStore(), [])
    ok(more == 0 and t.asked == [], "a rate far below the plan needs more minutes than this job buys at once, so it "
       "buys none: minutes that leave the walk too short are money for nothing")

    t = FakeTexel(fail=True)
    log = []
    more, usdg, tx = rungs.buy_minutes(CFG, PLAN80, RATE, 990, "i", t, FakeStore(), log)
    ok(t.asked == [(5, 5 * 10383 + 10383)] and more == 0 and usdg == 0 and tx is None
       and [x["what"] for x in log] == ["minutes-refused"],
       "a seller that refuses more minutes does not stop the run, and the refusal is written down")

    steps, _, _ = rungs.fit_walk(CFG, PLAN80, 1.0e8, 600)
    ok(steps % 1024 == 0 and walk_fits(CFG, PLAN80, 1.0e8, steps, 600),
       f"when no minutes can be bought the walk is cut to {steps} steps, which the paid time holds")

    class Gpu(FakeStore):
        def __init__(self, rows):
            FakeStore.__init__(self)
            self.rows = rows

        def lines(self, name):
            return self.rows if name == "gpu.jsonl" else FakeStore.lines(self, name)

    cfg = dict(CFG, texelGpu="rtx-4090")
    W = PLAN80["walkers"]
    rows = [{"day": "2026-12-21", "gpu": "rtx-4090", "addsPerSecond": 1.0e9, "limbs": 2, "walkers": W},
            {"day": "2026-12-22", "gpu": "rtx-4090", "addsPerSecond": RATE, "limbs": 2, "walkers": W},
            {"day": "2026-12-22", "gpu": "rtx-4090", "addsPerSecond": 3.4e9, "limbs": 1, "walkers": 65536},
            {"day": "2026-12-22", "gpu": None, "addsPerSecond": None}]
    ok(rungs.last_rate(cfg, Gpu(rows), 2, W) == (RATE, "2026-12-22"),
       "a run whose probe says nothing takes the last rate measured at its own curve size")
    ok(rungs.last_rate(cfg, Gpu(rows), 1, 65536) == (3.4e9, "2026-12-22"), "each curve size keeps its own rate")
    ok(rungs.last_rate(cfg, Gpu(rows), 3, W) == (None, None) and rungs.last_rate(cfg, Gpu(rows), 2, 1024) == (None, None),
       "a rate from another curve size or another number of walkers is not used")
    ok(rungs.last_rate(cfg, Gpu([]), 2, W) == (None, None), "with no rate ever measured, there is none to use")
    ok(rungs.last_rate(dict(cfg, texelGpu="other"), Gpu(rows), 2, W) == (None, None),
       "a rate from another card is not used")
    ok(rungs.curve_limbs(7) == 1 and rungs.curve_limbs(8) == 2,
       "rung 7 walks on a curve of one limb and rung 8 on one of two, so their rates are not interchangeable")

    slow, _, _ = rungs.fit_walk(CFG, PLAN80, 5.0e8, 990)
    ok(slow < PLAN80["steps"] and walk_fits(CFG, PLAN80, 5.0e8, slow, 990),
       f"with no rate known, the walk is sized for a rate well below the card's and still fits ({slow} steps)")

    for have in (0, 10, 31, 60, 120):
        steps, tries, _ = rungs.fit_walk(CFG, PLAN80, RATE, have)
        ok(steps >= 1024 and steps % 1024 == 0 and tries == 1 and (have < 60 or walk_fits(CFG, PLAN80, RATE, steps, have)),
           f"with {have} s paid for, the walk is {steps} steps, never zero")


def main():
    source = sys.argv[1] if len(sys.argv) > 1 else os.path.join(PKG, "BellwetherCurves.sol")
    check_isolated_import()
    check_encodings()
    check_curves(source)
    check_solver()
    check_ssh_shapes()
    check_terms()
    check_timing()
    print(f"\n{len(FAILS)} failed" if FAILS else "\nall offline checks passed")
    sys.exit(1 if FAILS else 0)


if __name__ == "__main__":
    main()
