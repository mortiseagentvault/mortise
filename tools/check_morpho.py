# Compare Morpho Blue runtime code on chain 4663 with a local build of morpho-blue v1.0.0.
import json, os, urllib.request

MORPHO = "0x9D53d5E3bd5E8d4Cbfa6DB1ca238AEA02E651010"
ART = "/root/mortise/lib/morpho-blue/out/Morpho.sol/Morpho.json"


def rpc(method, params):
    req = urllib.request.Request(os.environ["ALCHEMY_RPC"],
                                 data=json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode(),
                                 headers={"content-type": "application/json", "user-agent": "mortise-ref-check/1.0"})
    return json.load(urllib.request.urlopen(req, timeout=60))["result"]


def strip_metadata(code):
    n = int.from_bytes(code[-2:], "big")
    return code[:-(n + 2)]


def masked(code, refs):
    b = bytearray(code)
    for items in refs.values():
        for r in items:
            b[r["start"]:r["start"] + r["length"]] = bytes(r["length"])
    return bytes(b)


art = json.load(open(ART))
local = bytes.fromhex(art["deployedBytecode"]["object"].removeprefix("0x"))
refs = art["deployedBytecode"].get("immutableReferences", {})
chain = bytes.fromhex(rpc("eth_getCode", [MORPHO, "latest"]).removeprefix("0x"))
print("compiler:", art["metadata"]["compiler"]["version"])
print("code bytes chain/local:", len(chain), len(local))
print("exact match (immutables masked):", masked(chain, refs) == masked(local, refs))
print("match without metadata (immutables masked):",
      masked(strip_metadata(chain), refs) == masked(strip_metadata(local), refs))
