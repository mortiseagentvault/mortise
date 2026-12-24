#!/usr/bin/env python3
"""Asks real nodes for the user's branch: Robinhood Chain as it is, and a local node whose store holds an entry.

usage: capture.py <slots binary> <Robinhood Chain RPC> <local anvil RPC>
"""
import hashlib, json, subprocess, sys, urllib.request

def rpc(url, method, params):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    req = urllib.request.Request(url, body, {"content-type": "application/json", "user-agent": "policy-vaults capture.py"})
    out = json.load(urllib.request.urlopen(req, timeout=40))
    if "error" in out:
        raise SystemExit(f"{method}: {out['error']}")
    return out["result"]

def capture(url, name, store, slot, back):
    number = hex(int(rpc(url, "eth_blockNumber", []), 16) - back)
    block = rpc(url, "eth_getBlockByNumber", [number, False])
    proof = rpc(url, "eth_getProof", [store, [slot], number])
    value = "0x" + proof["storageProof"][0]["value"][2:].rjust(64, "0")
    out = {"chain": int(rpc(url, "eth_chainId", []), 16), "block": int(number, 16), "blockHash": block["hash"],
           "stateRoot": block["stateRoot"], "slot": slot, "value": value, "proof": proof}
    json.dump(out, open(f"fixtures/{name}.json", "w"), indent=1)
    print(name, "block", out["block"], "account nodes", len(proof["accountProof"]),
          "storage nodes", len(proof["storageProof"][0]["proof"]), "value", value)

slots, live, local = sys.argv[1:4]
store, slot, value = subprocess.run([slots], capture_output=True, text=True, check=True).stdout.split()
capture(live, "robinhood", store, slot, 30)
rpc(local, "anvil_setCode", [store, "0x00"])
rpc(local, "anvil_setStorageAt", [store, slot, value])
for i in range(300):  # other users' entries, and other accounts, so that the tries have branches
    other = "0x" + hashlib.sha256(b"entry %d" % i).hexdigest()
    rpc(local, "anvil_setStorageAt", [store, other, "0x" + hashlib.sha256(b"value %d" % i).hexdigest()])
    rpc(local, "anvil_setBalance", ["0x" + hashlib.sha256(b"account %d" % i).hexdigest()[:40], "0x1"])
rpc(local, "evm_mine", [])
capture(local, "updated", store, slot, 0)
