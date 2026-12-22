#!/usr/bin/env python3
"""Unit checks of tenny.py on real data, no network: hashes against known values, the seal point of the first live
speed test (test 1, sealed 8 Dec 2026), the curve file against the deployed source, and the report checker.

usage: test_units.py [path to BellwetherCurves.sol]   (the curve-file check runs only when the path is given)
"""
import hashlib
import json
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))
import abi  # noqa: E402
import common  # noqa: E402
import raeto  # noqa: E402
import report  # noqa: E402
import tenny  # noqa: E402

FAILS = []


def ok(cond, what):
    print(("ok   " if cond else "FAIL ") + what)
    if not cond:
        FAILS.append(what)


ok(abi.keccak(b"").hex() == "c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470", "keccak of empty")
ok(abi.selector("transfer(address,uint256)") == "a9059cbb", "selector transfer")
ok(abi.topic("LevelSet(address,uint8)") ==
   "0x7372b0f28ef73aa44027ceb657358d22ed5f19e882632ad90b7e54e6888a2e2f", "LevelSet topic (from cast sig-event)")
ok(abi.topic("Triggered(address,uint8)") ==
   "0xd4df93cc0ea765dcf752fb3d379086e2ba0d5170aad896df2498d84d648c0ba7", "Triggered topic (from cast sig-event)")
ok(abi.calldata("openTest(uint256)", 144) == "0x" + abi.selector("openTest(uint256)") + format(144, "064x"),
   "openTest calldata")

# Test 1 on mainnet: opened in L2 block 132971087, seed block 132971091 with this hash; the ladder stored curve 2 and
# this point (testOf(1) read from Robinhood Chain).
with open(os.path.join(os.path.dirname(HERE), "speed_curves.json")) as f:
    primes = json.load(f)["p"]
curve, x, y, kept = tenny.seal_point(
    primes, "0x3cb48f8712f0b2D3f764D3938Cf0B799207b1574", 1, 144,
    bytes.fromhex("9207a97ae45034dfcb60205c8fe8821e0651598201875665b533ef9403181b61"))
ok(curve == 2, f"test 1 curve {curve} == 2")
ok(x == 18091384969924411375872525893108626628629259, "test 1 qx equals the chain")
ok(kept == 2207500418295243287952914595531690977332715, "test 1 qy equals the chain")
p = int(primes["144"]["2"])
ok(y * y % p == (x ** 3 + 7) % p, "y is on the curve")

if len(sys.argv) > 1:
    src = open(sys.argv[1]).read()
    ok(hashlib.sha256(src.encode()).hexdigest() == json.load(open(os.path.join(os.path.dirname(HERE),
                                                                                "speed_curves.json")))["sha256"],
       "BellwetherCurves.sol is the deployed source")
    pat = r"if \(bits == (\d+) && index == (\d+)\) \{\s*return \(\s*(0x[0-9a-f]+),"
    found = {(m[1], m[2]): int(m[3], 16) for m in re.finditer(pat, src)}
    ok(len(found) == 24 and all(int(primes[b][i]) == v for (b, i), v in found.items()),
       "the 24 primes equal the source")

good = ("Tenny sealed its speed tests of every size today. The Bellwether signal shows no alert, and Tenny's "
        "lease is live.")
ok(report.check_text(good) == [], "a plain summary passes")
for bad, why in [
        ("Tenny sealed three speed tests today; the Bellwether signal is 3.", "digits and number words"),
        ("The Bellwether signal is going to rise and vault owners should act now.", "prediction and advice"),
        ("Quantum computers are close to breaking these curves. Buy MORTISE.", "prediction and a buy call"),
        ("i think WE sealed the tests today and nothing else happened at all.", "I and we in any case"),
        ("Tenny sealed the tests today. Details at https://example.com and @mortisevault.", "links and handles"),
        ("Tenny sealed the tests in 0xabcdef today and the signal shows no alert.", "hex"),
        ("The pot holds 0.37 ETH today and Tenny sealed the tests.", "a number"),
        ("Tenny sealed the second test after the first one expired today.", "ordinals")]:
    ok(report.check_text(bad) != [], f"refused: {why}")
F = {"bellwether": {"signal": 0}, "vaultPaused": False, "triggersToday": [], "warnings": [], "errors": [],
     "testsToday": [{"status": "sealed"}, {"status": "sealed"}, {"status": "sealed"}]}
ok(report.check_text(good, F) == [], "a summary true to the facts passes")
ok(report.check_text("Tenny sealed its speed tests today, there was no alert and the vault was not paused.", F) == [],
   "negated alert and pause pass")
for bad, why in [
        ("The Bellwether signal shows an alert and all of the speed tests failed, so the vault was paused today.",
         "alert, failure and pause that did not happen"),
        ("Tenny sealed its tests today. The pot grew sharply and quantum progress keeps accelerating.", "a trend"),
        ("Tenny sealed its tests today, though one warning came up about the lease.", "a warning that is not there")]:
    ok(report.check_text(bad, F) != [], f"refused against the facts: {why}")
F2 = dict(F, testsToday=[{"status": "missed"}])
ok(report.check_text("Tenny sealed every speed test today and the signal shows no alert.", F2) != [],
   "refused: sealed, when Tenny sealed none")
F3 = dict(F, bellwether={"signal": 2}, vaultPaused=True, warnings=["paused"])
ok(report.check_text("Tenny sealed its speed tests today. The Bellwether signal shows no alert and no vault was "
                    "paused.", F3) != [], "refused: denying an alert and a pause that happened")
ok(report.check_text("Tenny sealed its speed tests today and none were missed. The Bellwether signal shows no alert.",
                   F) == [], "a bare none negates a missed test")
F4 = dict(F, lease={"live": False}, warnings=["lease ended or expired"])
ok(report.check_text("Tenny sealed its speed tests today. Tenny's lease has expired and needs renewing from the app.",
                    F4) == [], "an expired lease passes when the lease is not live")
ok(report.check_text("Tenny sealed some speed tests today, but a test failed to send.", dict(F, errors=["x"]))
   == [], "a failure may be described when the report lists an error")
ok(report.check_text("Tenny sealed its speed tests today, though the second one expired.", dict(F, lease={"live": True}))
   != [], "an expired test is still refused while the lease is live")
for old in ["Tenny sealed three speed tests today, with no tests missed. The Bellwether signal indicates no alert. The "
            "research pot has increased slightly. Tenny's lease remains active with just under a month left.",
            "Tenny sealed speed tests today, with no tests missed. The Bellwether signal indicates no alert. The research "
            "pot has grown. Tenny's lease remains active with days left."]:
    ok(report.check_text(old, F) != [], "a summary about the pot growing is refused")
ok(report.check_text("Tenny sealed every speed test that came due today, and no seal window passed without a seal. "
                   "The Bellwether signal shows no alert. There are no warnings for the day.", F) == [],
   "'no seal window passed without a seal' does not deny a seal")
ok(report.check_text("Tenny opened its speed tests today without a seal. The Bellwether signal shows no alert.", F)
   != [], "a test left without a seal is still refused")
for txt in ['No tests were sealed; Tenny left them without a seal.', 'Tenny sealed nothing. No test passed without a seal being missed.', 'There was no alert, but Tenny left every speed test without a seal.', 'The Bellwether signal shows no alert, and Tenny ended the day without a seal on any speed test.', "No alert today; Tenny's speed tests ended without a seal.", 'No alert came from the Bellwether signal, and Tenny left its speed tests without sealing them.', 'No seal window was met by Tenny today.', 'Tenny reached no seal window in time today.', 'Tenny closed no seal windows today.', "Tenny's speed tests remain unsealed today."]:
    ok(report.check_text(txt, F) != [], "refused, denies a seal: " + txt[:40])
ok(report.check_text("Tenny sealed every speed test that came due today, and no seal window passed without a seal. "
                   "The Bellwether signal shows no alert.", dict(F, testsToday=[{"status": "sealed"}, {"status": "missed"}]))
   != [], "the double negation is not accepted when a test was missed")
ok(report.check_text("Tenny did not seal any speed test today. The Bellwether signal shows no alert.", F) != [],
   "denying a seal that happened is still refused")
ok(tenny.EXPIRED == "0x" + abi.selector("Expired()") and len(tenny.EXPIRED) == 10, "Expired() selector")

# Raeto: Fable first, raeto/auto only when the Fable call fails; unknown costs count against the budget.
import tempfile
tmp = tempfile.mkdtemp()
kf = os.path.join(tmp, "k")
with open(kf, "w") as fh:
    fh.write("rk_test")
os.chmod(kf, 0o600)
RC = {"raetoKeyFile": kf, "raetoApi": "https://raeto.invalid", "raetoModel": "anthropic/claude-fable-5.2",
      "raetoFallbackModel": "raeto/auto", "raetoDailyUsd": 2.0, "raetoReserveUsd": 0.2, "raetoUnknownCostUsd": 0.2,
      "raetoMaxTokens": 600}


def fake_raeto(fail, sub):
    calls = []
    r = raeto.Raeto(RC, common.Store(os.path.join(tmp, sub)))
    os.makedirs(r.s.root, exist_ok=True)

    def http(method, path, body=None):
        calls.append(body["model"])
        if body["model"] in fail:
            raise common.Stop("Raeto /v1/chat/completions answered HTTP 404: no such model")
        return 200, {"model": body["model"] + "-served", "choices": [{"message": {"content": " ok "}}]}, \
            {"X-Raeto-Cost": "0.001"}
    r.http = http
    return r, calls


r, calls = fake_raeto(set(), "a")
ok(r.chat([], "t") == ("ok", 0.001, "anthropic/claude-fable-5.2-served", "anthropic/claude-fable-5.2")
   and calls == ["anthropic/claude-fable-5.2"],
   "Raeto: Fable answers, no fallback call")
r, calls = fake_raeto({"anthropic/claude-fable-5.2"}, "b")
ok(r.chat([], "t")[2:] == ("raeto/auto-served", "raeto/auto") and calls == ["anthropic/claude-fable-5.2", "raeto/auto"],
   "Raeto: Fable fails, raeto/auto answers")
rows = r.s.lines("raeto.jsonl")
ok(len(rows) == 2 and rows[0]["status"] == "error" and rows[0]["requestedModel"] == "anthropic/claude-fable-5.2"
   and abs(r.spent_today() - 0.201) < 1e-9, "Raeto: the failed call is logged and counted as an unknown cost")
r, calls = fake_raeto({"anthropic/claude-fable-5.2", "raeto/auto"}, "c")
try:
    r.chat([], "t")
    ok(False, "Raeto: both models fail, the call stops")
except common.Stop:
    ok(calls == ["anthropic/claude-fable-5.2", "raeto/auto"], "Raeto: both models fail, the call stops")
r, calls = fake_raeto({"anthropic/claude-fable-5.2", "raeto/auto"}, "d")
for _ in range(5):
    try:
        r.chat([], "t")
    except common.Stop:
        pass
r3, calls3 = fake_raeto(set(), "f")
r3.http = lambda m, p, body=None: (calls3.append(body["model"]) or (
    200, {"model": body["model"], "choices": [{"message": {"content": "Tenny sealed its tests and"},
                                                "finish_reason": "length" if body["model"] != "raeto/auto" else "stop"}]},
    {"x-raeto-cost": "0.01"}))
ok(r3.chat([], "t")[3] == "raeto/auto" and calls3 == ["anthropic/claude-fable-5.2", "raeto/auto"],
   "Raeto: an answer cut off at max_tokens counts as failed")
n = len(calls)
r2, calls2 = fake_raeto(set(), "e")
r2.http = lambda m, p, body=None: (calls2.append(body["model"]) or (
    200, {"error": {"message": "upstream down"}} if body["model"] != "raeto/auto" else
    {"model": "x", "choices": [{"message": {"content": "fine"}}]}, {"x-raeto-cost": "0"}))
ok(r2.chat([], "t")[0] == "fine" and calls2 == ["anthropic/claude-fable-5.2", "raeto/auto"]
   and r2.s.lines("raeto.jsonl")[0].get("error"), "Raeto: HTTP 200 with an error body falls back")
try:
    r.chat([], "t")
    over = False
except common.Stop as e:
    over = str(e).startswith("Raeto budget") and len(calls) == n
ok(over and r.spent_today() <= RC["raetoDailyUsd"],
   f"Raeto: unknown costs stop calls at the daily budget ({len(calls)} calls, {r.spent_today():.1f} USD counted)")

os.environ["TENNY_TEST_HIDE"] = "1"
common.SECRETS.append("supersecretpassword123")
ok("supersecret" not in common.mask("x supersecretpassword123 y"), "mask hides a secret")
ok("abc123" not in common.mask("https://robinhood-mainnet.g.alchemy.com/v2/abc123def"), "mask hides an Alchemy key")

print("UNITS_OK" if not FAILS else f"UNITS_FAILED: {len(FAILS)}")
sys.exit(1 if FAILS else 0)
