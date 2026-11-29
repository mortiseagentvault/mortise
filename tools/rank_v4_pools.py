"""Rank the cached Uniswap v4 USDG pools whose other token is in a given list, by in-range liquidity.

Usage: rank_v4_pools.py BLOCK TOKEN [TOKEN ...]  (0x0000000000000000000000000000000000000000 is ETH)
Reads ALCHEMY_RPC from the environment and never prints it.
"""

import json
import os
import sys
import time
import urllib.error
import urllib.request

RPC = os.environ["ALCHEMY_RPC"]
USDG = "0x5fc5360d0400a0fd4f2af552add042d716f1d168"
POOL_MANAGER = "0x8366a39cc670b4001a1121b8f6a443a643e40951"
MORPHO = "0x9d53d5e3bd5e8d4cbfa6db1ca238aea02e651010"
WETH = "0x0bd7d308f8e1639fab988df18a8011f41eacad73"
POOLS_SLOT = 6
LIQUIDITY_OFFSET = 3


RC = [
    0x0000000000000001, 0x0000000000008082, 0x800000000000808A, 0x8000000080008000,
    0x000000000000808B, 0x0000000080000001, 0x8000000080008081, 0x8000000000008009,
    0x000000000000008A, 0x0000000000000088, 0x0000000080008009, 0x000000008000000A,
    0x000000008000808B, 0x800000000000008B, 0x8000000000008089, 0x8000000000008003,
    0x8000000000008002, 0x8000000000000080, 0x000000000000800A, 0x800000008000000A,
    0x8000000080008081, 0x8000000000008080, 0x0000000080000001, 0x8000000080008008,
]
ROT = [
    [0, 36, 3, 41, 18], [1, 44, 10, 45, 2], [62, 6, 43, 15, 61],
    [28, 55, 25, 21, 56], [27, 20, 39, 8, 14],
]
M = (1 << 64) - 1


def k(data):
    rate = 136
    msg = bytearray(data) + b"\x01" + bytes((-len(data) - 1) % rate)
    msg[-1] |= 0x80
    s = [[0] * 5 for _ in range(5)]
    for off in range(0, len(msg), rate):
        block = msg[off : off + rate]
        for i in range(rate // 8):
            s[i % 5][i // 5] ^= int.from_bytes(block[8 * i : 8 * i + 8], "little")
        for rc in RC:
            c = [s[x][0] ^ s[x][1] ^ s[x][2] ^ s[x][3] ^ s[x][4] for x in range(5)]
            d = [c[(x - 1) % 5] ^ (((c[(x + 1) % 5] << 1) | (c[(x + 1) % 5] >> 63)) & M) for x in range(5)]
            s = [[s[x][y] ^ d[x] for y in range(5)] for x in range(5)]
            b = [[0] * 5 for _ in range(5)]
            for x in range(5):
                for y in range(5):
                    r = ROT[x][y]
                    v = s[x][y]
                    b[y][(2 * x + 3 * y) % 5] = ((v << r) | (v >> (64 - r))) & M if r else v
            s = [[b[x][y] ^ ((~b[(x + 1) % 5][y]) & b[(x + 2) % 5][y]) for y in range(5)] for x in range(5)]
            s[0][0] ^= rc
    out = b"".join(s[i % 5][i // 5].to_bytes(8, "little") for i in range(4))
    return out



def selector(sig):
    return "0x" + k(sig.encode())[:4].hex()


TOPIC_INITIALIZE = "0x" + k(b"Initialize(bytes32,address,address,uint24,int24,address,uint160,int24)").hex()
TOPIC_CREATE_MARKET = "0x" + k(b"CreateMarket(bytes32,(address,address,address,address,uint256))").hex()


class RpcError(Exception):
    pass


def rpc(method, params):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    req = urllib.request.Request(
        RPC, data=body, headers={"Content-Type": "application/json", "User-Agent": "mortise-ref-check/1.0"}
    )
    try:
        reply = json.load(urllib.request.urlopen(req, timeout=60))
    except urllib.error.HTTPError as exc:
        # The body is the node's JSON error; it never contains the URL.
        try:
            reply = json.loads(exc.read().decode("utf-8", "replace"))
        except Exception:
            raise RpcError(f"HTTP {exc.code}") from None
    except Exception as exc:  # never echo the URL
        raise RpcError(type(exc).__name__) from None
    if "error" in reply:
        raise RpcError(str(reply["error"].get("message", "rpc error"))[:200])
    return reply["result"]


def rpc_batch(calls, size=25):
    """Runs [(method, params), ...] as small JSON-RPC batches, waiting and retrying when the node
    reports that the per-second compute budget is used up. Returns the results in order."""
    results = []
    for i in range(0, len(calls), size):
        chunk = calls[i : i + size]
        body = json.dumps(
            [{"jsonrpc": "2.0", "id": j, "method": m, "params": p} for j, (m, p) in enumerate(chunk)]
        ).encode()
        for attempt in range(1, 11):
            req = urllib.request.Request(
                RPC, data=body, headers={"Content-Type": "application/json", "User-Agent": "mortise-ref-check/1.0"}
            )
            try:
                replies = json.load(urllib.request.urlopen(req, timeout=120))
            except urllib.error.HTTPError as exc:
                if exc.code != 429:
                    raise RpcError(f"HTTP {exc.code}") from None
                replies = None
            except Exception as exc:  # never echo the URL
                raise RpcError(type(exc).__name__) from None
            if isinstance(replies, dict):
                replies = [replies]
            throttled = replies is None or any(
                "compute units" in str(r.get("error", {}).get("message", "")) for r in replies
            )
            if not throttled:
                break
            time.sleep(attempt)
        else:
            raise RpcError("still throttled after 10 attempts")
        by_id = {r["id"]: r for r in replies}
        for j in range(len(chunk)):
            r = by_id[j]
            if "error" in r:
                raise RpcError(str(r["error"].get("message", "rpc error"))[:200])
            results.append(r["result"])
    return results


def symbol(token, block):
    if int(token, 16) == 0:
        return "ETH"
    try:
        raw = bytes.fromhex(rpc("eth_call", [{"to": token, "data": selector("symbol()")}, hex(block)])[2:])
        n = int.from_bytes(raw[32:64], "big")
        return raw[64 : 64 + n].decode("utf-8", "replace")
    except Exception:
        return "?"


def main():
    block = int(sys.argv[1])
    wanted = {t.lower() for t in sys.argv[2:]}
    logs = json.load(open(f"ref/v4_usdg_initialize_{block}.json"))
    pools = []
    for log in logs:
        c0 = "0x" + log["topics"][2][-40:]
        c1 = "0x" + log["topics"][3][-40:]
        other = c1 if c0 == USDG else c0
        if other not in wanted:
            continue
        d = bytes.fromhex(log["data"][2:])
        fee = int.from_bytes(d[0:32], "big")
        spacing = int.from_bytes(d[32:64], "big")
        spacing = spacing - (1 << 256) if spacing >> 255 else spacing
        hooks = "0x" + d[64:96].hex()[-40:]
        pools.append({"id": log["topics"][1], "c0": c0, "c1": c1, "fee": fee, "spacing": spacing, "hooks": hooks})
    print(f"block {block}: {len(pools)} USDG pools against the listed tokens", flush=True)

    ext = selector("extsload(bytes32)")
    calls = []
    for p in pools:
        state = int.from_bytes(k(bytes.fromhex(p["id"][2:]) + POOLS_SLOT.to_bytes(32, "big")), "big")
        for offset in (0, LIQUIDITY_OFFSET):
            slot = (state + offset).to_bytes(32, "big").hex()
            calls.append(("eth_call", [{"to": POOL_MANAGER, "data": ext + slot}, hex(block)]))
    results = rpc_batch(calls)
    for i, p in enumerate(pools):
        p["sqrtPriceX96"] = int(results[2 * i], 16) & ((1 << 160) - 1)
        p["liquidity"] = int(results[2 * i + 1], 16)
    pools.sort(key=lambda p: p["liquidity"], reverse=True)
    names = {}
    for p in pools[:20]:
        if p["liquidity"] == 0:
            break
        for c in (p["c0"], p["c1"]):
            if c not in names:
                names[c] = symbol(c, block)
        print(
            f"  L={p['liquidity']} {names[p['c0']]}/{names[p['c1']]} id={p['id']} c0={p['c0']} c1={p['c1']} "
            f"fee={p['fee']} spacing={p['spacing']} hooks={p['hooks']} sqrtPriceX96={p['sqrtPriceX96']}",
            flush=True,
        )


if __name__ == "__main__":
    main()
