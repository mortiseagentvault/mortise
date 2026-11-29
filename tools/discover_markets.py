"""List the real USDG markets on Robinhood Chain: Uniswap v4 pools and Morpho Blue markets.

Reads ALCHEMY_RPC from the environment and never prints it.
"""

import collections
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


def word(addr):
    return "0x" + addr[2:].lower().rjust(64, "0")


def deploy_block(addr, latest):
    lo, hi = 0, latest
    while lo < hi:
        mid = (lo + hi) // 2
        if rpc("eth_getCode", [addr, hex(mid)]) not in ("0x", ""):
            hi = mid
        else:
            lo = mid + 1
    return lo


MAX_LOG_REQUESTS = 400
log_requests = 0


def get_logs(addr, topics, start, end):
    global log_requests
    log_requests += 1
    if log_requests > MAX_LOG_REQUESTS:
        raise RpcError(f"stopped after {MAX_LOG_REQUESTS} eth_getLogs requests")
    try:
        return rpc("eth_getLogs", [{"address": addr, "topics": topics, "fromBlock": hex(start), "toBlock": hex(end)}])
    except RpcError as exc:
        # Split only when the node refuses the size of the range; any other error stops the run.
        too_big = any(w in str(exc).lower() for w in ("range", "limit", "exceed", "too many", "10000", "size"))
        if log_requests == 1:
            print(f"first eth_getLogs over {end - start + 1} blocks refused: {exc}")
        if start == end or not too_big:
            raise
        mid = (start + end) // 2
        return get_logs(addr, topics, start, mid) + get_logs(addr, topics, mid + 1, end)


def call(to, data, block):
    return rpc("eth_call", [{"to": to, "data": data}, hex(block)])


def symbol(token, block):
    if int(token, 16) == 0:
        return "ETH"
    try:
        raw = bytes.fromhex(call(token, selector("symbol()"), block)[2:])
        if len(raw) >= 96:
            n = int.from_bytes(raw[32:64], "big")
            return raw[64 : 64 + n].decode("utf-8", "replace")
        return raw.rstrip(b"\0").decode("utf-8", "replace")
    except Exception:
        return "?"


def decimals(token, block):
    if int(token, 16) == 0:
        return 18
    try:
        return int(call(token, selector("decimals()"), block), 16)
    except Exception:
        return -1


def signed(value, bits):
    return value - (1 << bits) if value >= 1 << (bits - 1) else value


def main():
    block = int(sys.argv[1]) if len(sys.argv) > 1 else int(rpc("eth_blockNumber", []), 16)
    print(f"block {block}", flush=True)

    cache = f"ref/v4_usdg_initialize_{block}.json"
    if os.path.exists(cache):
        logs = json.load(open(cache))
        print(f"Initialize logs with USDG: {len(logs)} (cached in {cache})", flush=True)
    else:
        pm_start = deploy_block(POOL_MANAGER, block)
        print(f"PoolManager deployed at block {pm_start}", flush=True)
        logs = get_logs(POOL_MANAGER, [TOPIC_INITIALIZE, None, word(USDG)], pm_start, block)
        logs += get_logs(POOL_MANAGER, [TOPIC_INITIALIZE, None, None, word(USDG)], pm_start, block)
        logs = [{"topics": log["topics"], "data": log["data"]} for log in logs]
        os.makedirs("ref", exist_ok=True)
        json.dump(logs, open(cache, "w"))
        print(f"Initialize logs with USDG: {len(logs)} in {log_requests} eth_getLogs requests, saved to {cache}")

    pools = []
    for log in logs:
        c0 = "0x" + log["topics"][2][-40:]
        c1 = "0x" + log["topics"][3][-40:]
        d = bytes.fromhex(log["data"][2:])
        fee = int.from_bytes(d[0:32], "big")
        spacing = signed(int.from_bytes(d[32:64], "big"), 256)
        hooks = "0x" + d[64:96].hex()[-40:]
        pools.append([0, log["topics"][1], c0, c1, fee, spacing, hooks, c1 if c0 == USDG else c0])
    by_hook = collections.Counter(p[6] for p in pools)
    print(" pools per hook (top 8):")
    for hook, n in by_hook.most_common(8):
        print(f"  {hook} {n}")

    # Liquidity is read only for pools without a hook and for pools against ETH or WETH.
    candidates = [p for p in pools if int(p[6], 16) == 0 or int(p[7], 16) == 0 or p[7] == WETH]
    print(f" candidates (hookless or ETH/WETH): {len(candidates)}", flush=True)
    if len(candidates) > 3000:
        print(" too many candidates to read within the RPC budget; liquidity skipped", flush=True)
        candidates = []
    ext = selector("extsload(bytes32)")
    calls = []
    for p in candidates:
        state = int.from_bytes(k(bytes.fromhex(p[1][2:]) + POOLS_SLOT.to_bytes(32, "big")), "big")
        slot = (state + LIQUIDITY_OFFSET).to_bytes(32, "big").hex()
        calls.append(("eth_call", [{"to": POOL_MANAGER, "data": ext + slot}, hex(block)]))
    for p, result in zip(candidates, rpc_batch(calls)):
        p[0] = int(result, 16)
    candidates.sort(reverse=True)
    hookless = [p for p in candidates if int(p[6], 16) == 0 and p[0] > 0]
    eth = [p for p in candidates if (int(p[7], 16) == 0 or p[7] == WETH) and p[0] > 0]
    print(f" hookless with in-range liquidity: {len(hookless)}, ETH/WETH with in-range liquidity: {len(eth)}")
    for title, rows in (("top hookless", hookless[:10]), ("top ETH or WETH", eth[:6])):
        print(f" {title}:")
        for liquidity, pid, c0, c1, fee, spacing, hooks, other in rows:
            print(
                f"  L={liquidity} id={pid} c0={c0} c1={c1} fee={fee} spacing={spacing} hooks={hooks} "
                f"other={symbol(other, block)}/{decimals(other, block)}",
                flush=True,
            )

    mo_start = deploy_block(MORPHO, block)
    markets = []
    for log in get_logs(MORPHO, [TOPIC_CREATE_MARKET], mo_start, block):
        d = bytes.fromhex(log["data"][2:])
        loan = "0x" + d[0:32].hex()[-40:]
        if loan != USDG:
            continue
        mid = log["topics"][1]
        collateral = "0x" + d[32:64].hex()[-40:]
        oracle = "0x" + d[64:96].hex()[-40:]
        irm = "0x" + d[96:128].hex()[-40:]
        lltv = int.from_bytes(d[128:160], "big")
        m = bytes.fromhex(call(MORPHO, selector("market(bytes32)") + mid[2:], block)[2:])
        supply = int.from_bytes(m[0:32], "big")
        borrow = int.from_bytes(m[64:96], "big")
        markets.append((supply, mid, collateral, oracle, irm, lltv, borrow))
    markets.sort(reverse=True)
    print(f"morpho blue markets lending USDG: {len(markets)} (Morpho from block {mo_start})")
    for supply, mid, collateral, oracle, irm, lltv, borrow in markets[:12]:
        print(
            f"  supply={supply} borrow={borrow} id={mid} collateral={collateral}({symbol(collateral, block)}) "
            f"oracle={oracle} irm={irm} lltv={lltv}"
        )


if __name__ == "__main__":
    main()
