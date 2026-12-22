#!/usr/bin/env python3
"""Live gate of the exposure map: real Robinhood Chain through the RPC in the env file, read only.

  exposure_live.py --rpc-env /etc/mortise/rpc.env --out DIR [--blocks N]

1. Known holders get the class the chain says: two contracts owned by Mortise vaults locked with post-quantum keys,
   a beacon and a ProxyAdmin owned by one key, a ProxyAdmin owned by a TimelockController whose only proposer is a key.
2. A scan of the last N blocks into DIR writes the day's file: classes add up, no address in it.
"""
import argparse
import json
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))
import exposure as E  # noqa: E402
import chain  # noqa: E402
import common  # noqa: E402

FAILS = []


def ok(cond, what):
    print(("ok   " if cond else "FAIL ") + what, flush=True)
    if not cond:
        FAILS.append(what)


ap = argparse.ArgumentParser()
ap.add_argument("--rpc-env", required=True)
ap.add_argument("--out", required=True)
ap.add_argument("--blocks", type=int, default=300_000)
ap.add_argument("--rpc-host", help="host the URL must name (default: rpcHost of tenny.json)")
a = ap.parse_args()
cfg = json.load(open(os.path.join(os.path.dirname(HERE), "tenny.json")))
cfg.update(rpcEnvFile=a.rpc_env, stateDir=a.out, rpcHost=a.rpc_host or cfg["rpcHost"])
url = common.rpc_url(cfg)
common.SECRETS.extend([url, url.rsplit("/", 1)[-1]])
rpc = chain.Rpc(url)
ok(int(rpc.req("eth_chainId", []), 16) == 4663, "the RPC answers as Robinhood Chain")
os.makedirs(os.path.join(a.out, "exposure"), mode=0o700, exist_ok=True)

KNOWN = {  # contract: class of its owner, from the deploy and G9 records
    "0x34f6Da2b9EE2e97d77b0320B05A1584804f4D89d": ("pq", set()),  # Mortise router, admin vault A2 (Lock v2)
    "0xCd63640Db7B89424D38b1E9dEb265Ef28CF6775F": ("pq", set()),  # MortiseTestProtocol, vault 0x98bA (Lock v2)
    "0x684B641e6BA1e312699198493ce23b850733C1FA": ("exposed", set()),  # UpgradeableBeacon, one key
    "0x241966a3D309E06733cF29B6f8AFf713bCe18b0c": ("exposed", set()),  # OZ5 ProxyAdmin, one key
    "0x470400a6C7e4C7d2CB1260d961536f5ABdD19bC6": ("exposed", {"timelock"}),  # ProxyAdmin under a TimelockController
}
db = E.Db(os.path.join(a.out, "exposure", "known.sqlite"))
pacer = E.Pacer(cfg.get("exposureCuPerSecond", 300))
r = E.Reader(rpc, pacer)
blk = rpc.head() - cfg["confirmBlocks"]
owners = [E.ret_addr(*x) for x in r.calls([(c, "0x8da5cb5b") for c in KNOWN], blk)]
PROXY_ADMIN = "0x470400a6C7e4C7d2CB1260d961536f5ABdD19bC6"  # as the admin of a transparent proxy: followed
cl = E.Classifier(cfg, rpc, pacer, r, db, blk, follow=[PROXY_ADMIN])
cl.load([o for o in owners if o] + [PROXY_ADMIN])
for (c, (want, via)), o in zip(KNOWN.items(), owners):
    got = cl.cls(o) if o else None
    ok(got is not None and got[0] == want and set(got[1]) == via, f"{c[:10]} owner class {got} (want {want} {via})")
got = cl.cls(PROXY_ADMIN)
ok(got == ("exposed", frozenset({"timelock"})), f"a ProxyAdmin holding an upgrade right follows its timelock: {got}")

mdb = E.Db(os.path.join(a.out, "exposure", "map.sqlite"))
mdb.put("cursor", rpc.head() - a.blocks)
mdb.c.commit()
mdb.c.close()
m = E.scan(cfg, rpc, a.out)
p = os.path.join(a.out, "exposure", m["day"] + ".json")
ok(os.path.exists(p), "the day's file is written")
raw = open(p).read()
ok(not re.search(r"0x[0-9a-fA-F]{40}", raw), "the day's file holds no address")
ok(all(v >= 0 for r_ in m["rights"].values() for v in r_.values()) and sum(m["rights"]["owner"].values()) > 0,
   f"ownership rights found: {m['rights']['owner']}")
ok(m["safes"]["exposedKeysMeetThreshold"] <= m["safes"]["allSignersEcdsa"] <= m["safes"]["holding"],
   f"Safe numbers are consistent: {m['safes']}")
ok(m["lowerBound"] is True, "the map is marked a lower bound")
print("EXPOSURE_LIVE_OK" if not FAILS else f"EXPOSURE_LIVE_FAILED: {len(FAILS)}")
sys.exit(1 if FAILS else 0)
