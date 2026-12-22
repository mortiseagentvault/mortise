#!/usr/bin/env python3
"""Unit checks of the exposure map: ABI coding against cast's output, log parsing, holder classes, the aggregate and
the report lines. No network."""
import datetime
import json
import os
import re
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))
import exposure as E  # noqa: E402
from chain import RpcError  # noqa: E402
import common  # noqa: E402
import report  # noqa: E402

FAILS = []


def ok(cond, what):
    print(("ok   " if cond else "FAIL ") + what)
    if not cond:
        FAILS.append(what)


# ABI: encodings produced by cast 1.8.3
CAST_CALLS = ("0x82ad56cb" + "20".rjust(64, "0") + "2".rjust(64, "0") + "40".rjust(64, "0") + "e0".rjust(64, "0")
              + "34f6da2b9ee2e97d77b0320b05a1584804f4d89d".rjust(64, "0") + "1".rjust(64, "0") + "60".rjust(64, "0")
              + "4".rjust(64, "0") + "8da5cb5b".ljust(64, "0") + "1".rjust(64, "0") + "1".rjust(64, "0")
              + "60".rjust(64, "0") + "0".rjust(64, "0"))
ok(E.encode_aggregate3([("0x34f6Da2b9EE2e97d77b0320B05A1584804f4D89d", "0x8da5cb5b"),
                        ("0x0000000000000000000000000000000000000001", "0x")]) == CAST_CALLS,
   "aggregate3 calldata equals cast's")
CAST_RET = ("0x" + "20".rjust(64, "0") + "2".rjust(64, "0") + "40".rjust(64, "0") + "c0".rjust(64, "0")
            + "1".rjust(64, "0") + "40".rjust(64, "0") + "20".rjust(64, "0")
            + "f2c7a012fc08f1643b238d3b26fbe3ea7f5da50c".rjust(64, "0") + "0".rjust(64, "0") + "40".rjust(64, "0")
            + "0".rjust(64, "0"))
dec = E.decode_aggregate3(CAST_RET)
ok(len(dec) == 2 and dec[0][0] and not dec[1][0] and dec[1][1] == b""
   and E.ret_addr(*dec[0]) == "0xf2c7a012fc08f1643b238d3b26fbe3ea7f5da50c", "aggregate3 return data decodes")
arr = (64).to_bytes(32, "big") * 0 + (32).to_bytes(32, "big") + (2).to_bytes(32, "big") \
    + int("aa" * 20, 16).to_bytes(32, "big") + int("bb" * 20, 16).to_bytes(32, "big")
ok(E.ret_addrs(True, arr) == ["0x" + "aa" * 20, "0x" + "bb" * 20], "address[] decodes")
ok(E.ret_addrs(True, b"\x00" * 31 + b"\x20") is None and E.ret_addr(True, b"\x01" * 32) is None,
   "short or non-address return data is refused")

# logs: the latest event per emitter wins, in chain order whatever the order given
tmp = tempfile.mkdtemp()
db = E.Db(os.path.join(tmp, "m.sqlite"))
A, O1, O2 = "0x" + "11" * 20, "0x" + "22" * 20, "0x" + "33" * 20


def lg(t, a, block, idx, data="0x"):
    return {"topics": t, "address": a, "blockNumber": hex(block), "logIndex": hex(idx), "data": data}


E.apply_logs(db, [
    lg([E.T_OWNER, "0x" + "0" * 64, "0x" + O2[2:].rjust(64, "0")], A, 10, 2),
    lg([E.T_OWNER, "0x" + "0" * 64, "0x" + O1[2:].rjust(64, "0")], A, 10, 1),
    lg([E.T_ADMIN], O1, 5, 0, "0x" + "0" * 64 + O2[2:].rjust(64, "0")),
    lg([E.T_BEACON, "0x" + O1[2:].rjust(64, "0")], O2, 6, 0),
    lg([E.T_IMPL, "0x" + O1[2:].rjust(64, "0")], O2, 6, 1),
    lg([E.T_OWNER, "0x" + "0" * 64], O1, 7, 0),  # two topics: not Ownable's event
    lg([E.T_OWNER, "0x" + "0" * 64, "0x" + "ff" * 12 + "11" * 20], O1, 8, 0),  # a forged owner word
    lg([E.T_BEACON, "0x" + "ff" * 32], A, 9, 0),  # a forged beacon word
])
ok(db.c.execute("SELECT owner FROM owned WHERE contract = ?", (A,)).fetchone() == (O2,), "latest owner wins")
ok(db.c.execute("SELECT count(*) FROM owned").fetchone() == (1,),
   "a look-alike event with two topics and a forged owner word are skipped")
ok(db.c.execute("SELECT proxy, block FROM admin").fetchone() == (O1, 5) and db.c.execute(
   "SELECT beacon FROM beaconp").fetchall() == [(O1,)] and db.c.execute("SELECT block FROM impl").fetchone() == (6,),
   "admin, beacon and impl parsed with their blocks; a forged beacon word is skipped")
dirty = (32).to_bytes(32, "big") + (2).to_bytes(32, "big") + int("aa" * 20, 16).to_bytes(32, "big") + b"\xff" * 32
ok(E.ret_addrs(True, dirty) is None, "an address list with a forged word is refused whole")
ok(E.TL_ADMIN_ROLE == "0x5f58e3a2316349923ce3780f8d587db2d72378aed66a8261c916544fa6846ca5",
   "the OpenZeppelin 4 timelock admin role")

# classes
cl = E.Classifier({}, None, None, None, None, 0)
K1, K2, K3, U1 = ("0x" + c * 40 for c in "1234")
cl.info = {
    K1: {"kind": "eoa", "exposed": True}, K2: {"kind": "eoa", "exposed": True}, U1: {"kind": "eoa", "exposed": False},
    "s21": {"kind": "safe", "threshold": 2, "owners": [K1, U1, K2]},
    "s22": {"kind": "safe", "threshold": 2, "owners": [K1, U1]},
    "s11": {"kind": "safe", "threshold": 1, "owners": ["pq1", U1]},
    "pq1": {"kind": "pq"},
    "spq": {"kind": "safe", "threshold": 2, "owners": ["pq1", K1]},
    "pa": {"kind": "owned", "owner": "s22"},
    "tl_open": {"kind": "timelock", "proposers": [K1], "executors": [E.ZERO]},
    "tl_none": {"kind": "timelock", "proposers": [K1], "executors": []},
    "tl_key": {"kind": "timelock", "proposers": [K1], "executors": [U1]},
    "c1": {"kind": "owned", "owner": "c2"}, "c2": {"kind": "owned", "owner": "c1"},
}
ok(cl.cls("s21") == ("exposed", frozenset({"safe"})), "2-of-3 Safe with two exposed keys: exposed")
ok(cl.cls("s22") == ("key", frozenset({"safe"})), "2-of-2 Safe needing an unexposed key: key")
ok(cl.cls("s11")[0] == "key", "1-of-2 Safe: the weakest signer decides")
ok(cl.cls("spq")[0] == "pq", "2-of-2 Safe needing a Mortise vault: pq")
ok(cl.cls("pa") == ("key", frozenset({"safe"})), "a ProxyAdmin owned by a Safe follows the Safe")
ok(cl.cls("tl_open") == ("exposed", frozenset({"timelock"})), "timelock, exposed proposer, open executor: exposed")
ok(cl.cls("tl_none")[0] == "other", "timelock with no executor: other")
ok(cl.cls("tl_key")[0] == "key", "timelock with an unexposed executor: key")
ok(cl.cls("c1")[0] == "other", "an ownership cycle ends as other")
ok(cl.cls("0x" + "99" * 20)[0] == "other", "an address never read: other")

cl.info["smod"] = {"kind": "safe", "threshold": 1, "owners": ["pq1"], "modules": True}
ok(cl.cls("smod")[0] == "other", "a Safe that only a Mortise vault signs, but with a module: other, not pq")
chain = E.Classifier({}, None, None, None, None, 0)
names = ["a", "b", "c", "d", "e"]
chain.info = {n: {"kind": "owned", "owner": m} for n, m in zip(names, names[1:] + ["k"])}
chain.info["k"] = {"kind": "eoa", "exposed": True}
first = chain.cls("a")
ok(first[0] == "exposed" and chain.cls("e")[0] == "exposed", "a long owner chain ends at its key, in any order")
cyc = E.Classifier({}, None, None, None, None, 0)
cyc.info = {"x": {"kind": "owned", "owner": "y"}, "y": {"kind": "safe", "threshold": 1, "owners": ["x", K1]},
            K1: {"kind": "eoa", "exposed": True}}
ok(cyc.cls("x")[0] == "exposed" and cyc.cls("y")[0] == "exposed", "a cycle does not hide another path, any order")

# aggregate and report lines
rights = [("owner", K1, 1), ("owner", "s21", 1), ("owner", "pq1", 1), ("upgrade", "s22", 5), ("upgrade", None, 2),
          ("upgrade", "tl_open", 1)]
agg = E.aggregate(rights, cl)
ok(agg["rights"]["owner"] == {"exposed": 2, "key": 0, "pq": 1, "other": 0}, "owner rights counted by class")
ok(agg["rights"]["upgrade"] == {"exposed": 1, "key": 5, "pq": 0, "other": 2}, "upgrade rights weighted by proxies")
ok(agg["through"]["upgrade"] == {"safe": 5, "timelock": 1}, "rights through Safes and timelocks counted")
ok(agg["safes"] == {"holding": 2, "allSignersEcdsa": 2, "exposedKeysMeetThreshold": 1}
   and agg["timelocks"] == {"holding": 1, "exposedPath": 1} and agg["exposedKeysHoldingDirectly"] == 1,
   "Safes, timelocks and keys holding rights")
m = dict(agg, day="2026-12-22", block=1, previous={"day": "2026-12-21", "rights": {
    "owner": {"exposed": 3, "key": 0, "pq": 0, "other": 0}, "upgrade": {"exposed": 1, "key": 0, "pq": 0, "other": 0}}})
txt = report.exposure_summary(m)
ok("exposed -1 since 2026-12-21" in txt and "exposed +0 since" in txt, "change since the previous map")
ok(not re.search(r"0x[0-9a-fA-F]{6,}", txt) and K1[2:8] not in txt, "the report lines hold no address")
ok("lower bound" in txt, "the report says the numbers are a lower bound")
ok(not re.search(r"0x[0-9a-fA-F]{40}", json.dumps(agg)), "the day's aggregate holds no address")

# the report only takes a recent map
root = os.path.join(tmp, "exposure")
os.makedirs(root)
for d in ("2026-12-18", "2026-12-20"):
    with open(os.path.join(root, d + ".json"), "w") as fh:
        json.dump(dict(m, day=d, previous=None), fh)
cfg = {"stateDir": tmp}
ok("Quantum exposure map" in report.exposure_text(cfg, "2026-12-22"), "a map from two days before is shown")
ok(report.exposure_text(cfg, "2026-12-23") == "", "a map older than two days is not shown")
ok(report.exposure_text(cfg, "fork-d1") == "", "a fork test day shows no map")
with open(os.path.join(root, "2026-12-22.json"), "w") as fh:
    fh.write("{broken")
ok("unreadable" in report.exposure_text(cfg, "2026-12-22"), "a broken map file is reported, not fatal")
with open(os.path.join(root, "2026-12-22.json"), "w") as fh:
    fh.write("null")
ok("unreadable" in report.exposure_text(cfg, "2026-12-22"), "a map file of the wrong shape is reported, not fatal")
ok(E.latest(root)["day"] == "2026-12-20", "the newest readable map is used when the last one is broken")
ok(datetime.date.fromisoformat("2026-12-22"), "dates parse")

# ---------------------------------------------------------------- with a fake node

class FakeRpc:
    def __init__(self, handler):
        self.h, self.url, self.log = handler, "http://fake", []

    def req(self, method, params, tries=6, timeout=30):
        self.log.append((method, params))
        return self.h(method, params)


pacer = E.Pacer(10 ** 9)
E.RATE_WAITS = (0, 0)  # rate limits are waited out twice here, without sleeping


def multicall_handler(answer):
    """eth_call to multicall3: decode the calls and answer each with answer(target, data)."""
    def h(method, params):
        assert method == "eth_call"
        b = bytes.fromhex(params[0]["data"][10:])
        u = lambda i: int.from_bytes(b[i:i + 32], "big")  # noqa: E731
        n = u(32)
        out = []
        for k in range(n):
            t = 64 + u(64 + 32 * k)
            tgt = "0x" + b[t + 12:t + 32].hex()
            d = t + u(t + 64)
            out.append(answer(tgt, "0x" + b[d + 32:d + 32 + u(d)].hex()))
        if any(x == "BURN" for x in out) and n > 1:
            raise RpcError('{"code": -32000, "message": "out of gas"}')
        res = [(False, b"") if x in (None, "BURN") else (True, x) for x in out]
        heads, bodies, off = [], [], 32 * n
        for okk, data in res:
            body = (int(okk).to_bytes(32, "big") + (64).to_bytes(32, "big") + len(data).to_bytes(32, "big")
                    + data + b"\x00" * (-len(data) % 32))
            heads.append(off.to_bytes(32, "big"))
            bodies.append(body)
            off += len(body)
        return "0x" + ((32).to_bytes(32, "big") + n.to_bytes(32, "big") + b"".join(heads) + b"".join(bodies)).hex()
    return h


W = lambda a: int(a, 16).to_bytes(32, "big")  # noqa: E731
rd = E.Reader(FakeRpc(multicall_handler(lambda t, d: "BURN" if t == "0x" + "bb" * 20 else W(t))), pacer, batch=8)
calls = [("0x" + c * 20, "0x8da5cb5b") for c in ("01", "02", "bb", "03", "04")]
got = rd.calls(calls, 1)
ok([g[0] for g in got] == [True, True, False, True, True] and E.ret_addr(*got[4]) == "0x" + "04" * 20,
   "a gas-burning call fails alone; the batch around it is asked again in halves")
for err, why in [(RpcError('{"code": 429, "message": "Too Many Requests"}'), "a lasting rate limit"),
                 (RpcError('{"code": -32000, "message": "missing trie node"}'), "a state error"),
                 (common.Stop("RPC eth_call failed after 6 tries"), "a transport failure")]:
    def boom(m, p, err=err):
        raise err
    try:
        E.Reader(FakeRpc(boom), pacer).calls(calls, 1)
        ok(False, f"{why} stops the run")
    except common.Stop as e:
        ok(not isinstance(e, RpcError) or "rate" in str(e), f"{why} stops the run, nothing is guessed")
try:
    E.Reader(FakeRpc(lambda m, p: "0x"), pacer).calls(calls, 1)
    ok(False, "an empty multicall answer stops the run")
except common.Stop:
    ok(True, "an empty multicall answer stops the run")

# a short rate limit is waited out, a lasting one stops the run
rl = {"n": 2}


def rl_handler(method, params):
    if rl["n"]:
        rl["n"] -= 1
        raise RpcError('{"code": 429, "message": "Too Many Requests"}')
    return []


ok(E.fetch_logs(FakeRpc(rl_handler), pacer, {}, 0, 10, lambda lg, b: None, 100) > 0 and rl["n"] == 0,
   "eth_getLogs: a short rate limit is waited out")
rl["n"] = 5
try:
    E.fetch_logs(FakeRpc(rl_handler), pacer, {}, 0, 10, lambda lg, b: None, 100)
    ok(False, "eth_getLogs: a lasting rate limit stops the run")
except common.Stop as e:
    ok("rate-limiting" in str(e), "eth_getLogs: a lasting rate limit stops the run")
rl["n"] = 2
ok(E.Reader(FakeRpc(lambda m, p: rl_handler(m, p) or multicall_handler(lambda t, d: W(t))(m, p)), pacer)
   .calls(calls[:2], 1)[1][0], "eth_call: a short rate limit is waited out")

# Safe with a module and a signer that cannot sign: other, not dropped
mm = E.Classifier({}, None, None, None, None, 0)
mm.info = {"s": {"kind": "safe", "threshold": 2, "owners": [K1, "pa0"], "modules": True}, "pa0": {"kind": "none"},
           K1: {"kind": "eoa", "exposed": True}}
ok(mm.cls("s")[0] == "other", "a Safe with a module is never dropped as renounced")

# a map database of an older layout is moved aside and rebuilt
old = os.path.join(tmp, "old.sqlite")
import sqlite3  # noqa: E402
oc = sqlite3.connect(old)
oc.execute("CREATE TABLE admin (proxy TEXT PRIMARY KEY, admin TEXT)")
oc.commit()
oc.close()
nd = E.Db(old)
ok(nd.get("schema") == E.SCHEMA_VERSION and [r[1] for r in nd.c.execute("PRAGMA table_info(admin)")] ==
   ["proxy", "block"] and any(x.startswith("old.sqlite.old-") for x in os.listdir(tmp)),
   "a database of another layout is kept aside and rebuilt")

# fetch_logs: every block once, in order, through a suggested range and a timeout
seen, state = [], {"timeouts": 1}


def logs_handler(method, params):
    a, b = int(params[0]["fromBlock"], 16), int(params[0]["toBlock"], 16)
    if b - a + 1 > 700:
        raise RpcError('{"code": -32602, "message": "Log response size exceeded. this block range should '
                             'work: [0x%x, 0x%x]"}' % (a, a + 499))
    if state["timeouts"] and a > 1000:
        state["timeouts"] -= 1
        raise common.Stop("RPC eth_getLogs failed after 6 tries: timed out")
    return [{"b": a, "e": b}]


E.fetch_logs(FakeRpc(logs_handler), pacer, {}, 0, 4321, lambda lg, b: seen.extend((x["b"], x["e"]) for x in lg),
             100_000)
cover = []
for x, y in seen:
    cover += list(range(x, y + 1))
ok(cover == list(range(0, 4322)), "fetch_logs covers every block once after a suggested range and a timeout")

# scan_roles: a timelock found one level deeper keeps its own cursor
db2 = E.Db(os.path.join(tmp, "r.sqlite"))
asked = []


def roles_handler(method, params):
    asked.append((tuple(params[0]["address"]), int(params[0]["fromBlock"], 16), int(params[0]["toBlock"], 16)))
    return []


fr = FakeRpc(roles_handler)
E.scan_roles(fr, pacer, db2, ["t1"], 100)
E.scan_roles(fr, pacer, db2, ["t2"], 100)
asked.clear()
E.scan_roles(fr, pacer, db2, ["t1"], 200)
E.scan_roles(fr, pacer, db2, ["t2"], 200)
ok(asked == [(("t1",), 101, 200), (("t2",), 101, 200)], "each timelock reads roles from its own cursor")

# read_rights: beacons are not UUPS proxies, renounced rights are not counted, owner() wins over the event
db3 = E.Db(os.path.join(tmp, "rr.sqlite"))
P = {n: "0x" + c * 20 for n, c in [("tok", "a1"), ("pa", "a2"), ("tp", "a3"), ("bcn", "a4"), ("bp1", "a5"),
                                   ("bp2", "a6"), ("uups", "a7"), ("uups0", "a8"), ("noslot", "a9"), ("k1", "b1"),
                                   ("k2", "b2"), ("bcn0", "c4"), ("bp3", "c5"), ("ren", "c6")]}
db3.c.executemany("INSERT INTO owned VALUES (?, ?)", [(P["tok"], P["k2"]), (P["pa"], P["k1"]), (P["ren"], P["k1"])])
db3.c.execute("INSERT INTO admin VALUES (?, ?)", (P["tp"], 5))
db3.c.executemany("INSERT INTO beaconp VALUES (?, ?)", [(P["bp1"], P["bcn"]), (P["bp2"], P["bcn"]),
                                                        (P["bp3"], P["bcn0"])])
db3.c.executemany("INSERT INTO impl VALUES (?, ?)", [(P["bcn"], 1), (P["uups"], 1), (P["uups0"], 1),
                                                     (P["noslot"], 1), (P["tp"], 1)])
OWN = {P["tok"]: P["k1"], P["pa"]: P["k1"], P["ren"]: E.ZERO, P["bcn"]: P["k2"], P["bcn0"]: E.ZERO,
       P["uups"]: P["k2"], P["uups0"]: E.ZERO}


class FakeReader:
    slot_reads = 0

    def calls(self, calls, block="latest"):
        return [(True, W(OWN[t])) if t in OWN else (False, b"") for t, _ in calls]

    def many(self, method, params):
        FakeReader.slot_reads += len(params)
        out = []
        for p in params:
            if p[1] == E.SLOT_ADMIN:
                out.append("0x" + W(P["pa"]).hex() if p[0] == P["tp"] else "0x" + "0" * 64)
            else:
                out.append("0x" + "0" * 64 if p[0] in (P["noslot"], P["bcn"]) else "0x" + "11" * 32)
        return out


rights, admins = E.read_rights({}, FakeReader(), db3, 10)
ok(sorted(r for r in rights if r[0] == "owner") == sorted([("owner", P["k1"], 1), ("owner", P["k1"], 1)]),
   "owner rights: owner() wins over the event, a renounced owner is not counted")
up = sorted((r[1] or "", r[2]) for r in rights if r[0] == "upgrade")
ok(up == sorted([(P["pa"], 1), (P["k2"], 2), (P["k2"], 1)]),
   f"upgrade rights: transparent, beacon per proxy, UUPS with its slot; no beacon as UUPS, no renounced ({up})")
ok(admins == {P["pa"]}, "the transparent proxy's admin is the one owner() that is followed")
FakeReader.slot_reads = 0
again, _ = E.read_rights({}, FakeReader(), db3, 20)
ok(sorted(again, key=str) == sorted(rights, key=str) and FakeReader.slot_reads == 0, "cached slots are not read again")
db3.c.execute("UPDATE admin SET block = 15")
E.read_rights({}, FakeReader(), db3, 25)
ok(FakeReader.slot_reads == 1, "a proxy with a newer event has its slot read again")
E.read_rights({}, FakeReader(), db3, 25 + E.SLOT_REFRESH + 1)
ok(FakeReader.slot_reads == 1 + 4, "every slot is read again once it is a week old")
rn = E.Classifier({}, None, None, None, None, 0)
rn.info = {"pa0": {"kind": "none"}}
ok(E.aggregate([("upgrade", "pa0", 3)], rn)["rights"]["upgrade"] == {"exposed": 0, "key": 0, "pq": 0, "other": 0},
   "an upgrade right under a renounced ProxyAdmin is not counted")

print("EXPOSURE_UNITS_OK" if not FAILS else f"EXPOSURE_UNITS_FAILED: {len(FAILS)}")
sys.exit(1 if FAILS else 0)
