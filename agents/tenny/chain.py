"""JSON-RPC to Robinhood Chain, and reads of the Bellwether ladder, the guard and the Gate."""
import json
import re
import time
import urllib.error
import urllib.request

from abi import addr, calldata, words
from common import Stop, mask

class RpcError(Stop):
    """A JSON-RPC error answer. A Stop, so nothing uncaught can end a run without its report."""


def retry(fn, tries=12, delay=0.5):
    """For reads a node a block or two behind may not answer yet (a block it has not seen)."""
    for i in range(tries):
        try:
            v = fn()
            if v is not None:
                return v
        except RpcError:
            if i == tries - 1:
                raise
        time.sleep(delay)
    raise Stop("the node gave no answer after retries")


RATE_LIMITED = re.compile(r'"code": ?429|too many requests|rate limit|compute units per second', re.IGNORECASE)


class Rpc:
    def __init__(self, url):
        self.url = url
        self.n = 0
        self.span = 2_000_000

    def req(self, method, params, tries=6, timeout=30):
        self.n += 1
        body = json.dumps({"jsonrpc": "2.0", "id": self.n, "method": method, "params": params}).encode()
        last = None
        for i in range(tries):
            try:
                r = urllib.request.Request(self.url, body, {"content-type": "application/json", "user-agent": "tenny/1"})
                with urllib.request.urlopen(r, timeout=timeout) as resp:
                    j = json.loads(resp.read())
            except urllib.error.HTTPError as e:
                try:  # some nodes send JSON-RPC errors with HTTP 400
                    j = json.loads(e.read())
                except ValueError:
                    j = None
                if not (isinstance(j, dict) and "error" in j):
                    last = e
                    time.sleep(1 + i)
                    continue
            except (urllib.error.URLError, TimeoutError, OSError, ValueError) as e:
                last = e
                time.sleep(1 + i)
                continue
            if "error" in j:
                err = json.dumps(j["error"])
                if i < tries - 1 and RATE_LIMITED.search(err):  # a rate limit is not an answer: wait and ask again
                    last = err
                    time.sleep(min(30, 2 ** (i + 1)))
                    continue
                raise RpcError(mask(err[:400]))
            return j["result"]
        raise Stop(f"RPC {method} failed after {tries} tries: {mask(last)}")

    def call(self, to, data, block="latest", frm=None):
        tx = {"to": to, "data": data}
        if frm:
            tx["from"] = frm
        return self.req("eth_call", [tx, block if isinstance(block, str) else hex(block)])

    def head(self):
        return int(self.req("eth_blockNumber", []), 16)

    def block(self, n):
        return retry(lambda: self.req("eth_getBlockByNumber", [n if isinstance(n, str) else hex(n), False]))

    def balance(self, a):
        return int(self.req("eth_getBalance", [a, "latest"]), 16)

    def nonce(self, a, tag):
        return int(self.req("eth_getTransactionCount", [a, tag]), 16)

    def receipt(self, h):
        return self.req("eth_getTransactionReceipt", [h])

    def logs(self, address, topics, frm, to):
        """All logs in [frm, to]. A range the node refuses is cut to the limit it names, else halved; the span that
        worked is kept for the next call."""
        out, a, lag = [], frm, 0
        while a <= to:
            b = min(to, a + self.span - 1)
            try:
                out += self.req("eth_getLogs", [{"address": address, "topics": topics,
                                                 "fromBlock": hex(a), "toBlock": hex(b)}])
                a = b + 1
            except RpcError as e:
                if RATE_LIMITED.search(str(e)):
                    raise Stop(f"the RPC kept rate-limiting eth_getLogs: {e}")
                if re.search(r"beyond current head|cannot be found|after last accepted|not (yet )?available",
                             str(e), re.IGNORECASE) and lag < 20:
                    lag += 1  # the node has not seen the end of the range yet: same range again shortly
                    time.sleep(0.5)
                    continue
                if self.span <= 1000:
                    raise Stop(f"eth_getLogs refused even {self.span} blocks: {e}")
                m = re.search(r"only (\d+) are allowed|up to (?:a )?(\d+)[ -]block range|\[0x([0-9a-f]+), 0x([0-9a-f]+)\]",
                              str(e))
                if m and (m.group(1) or m.group(2)):
                    self.span = max(1000, min(self.span // 2, int(m.group(1) or m.group(2))))
                elif m and m.group(3):
                    self.span = max(1000, min(self.span // 2, int(m.group(4), 16) - int(m.group(3), 16) + 1))
                else:
                    self.span //= 2
        return out


# ---------------------------------------------------------------- chain reads

class Chain:
    def __init__(self, cfg, rpc):
        self.c, self.r = cfg, rpc
        self.ladder, self.guard, self.gate = cfg["ladder"], cfg["guard"], cfg["gate"]

    def u(self, to, sig, *args, block="latest"):
        if block == "latest":
            return words(self.r.call(to, calldata(sig, *args), block))
        return retry(lambda: words(self.r.call(to, calldata(sig, *args), block)))

    def signal(self):
        return self.u(self.ladder, "signal()")[0]

    def test(self, i, block="latest"):
        w = self.u(self.ladder, "testOf(uint256)", i, block=block)
        keys = ["bits", "curve", "openBlock", "openedAt", "sealSeq", "sealedAt", "took", "solver", "qx", "qy"]
        t = dict(zip(keys, w))
        t["solver"] = addr(t["solver"])
        return t

    def rung(self, i):
        w = self.u(self.ladder, "rungOf(uint256)", i)
        return {"k": w[0], "recipient": addr(w[1]), "fellAt": w[3], "finalAt": w[4], "claimed": bool(w[5])}

    def arb_block(self):
        return words(self.r.call(self.c["arbSys"], calldata("arbBlockNumber()")))[0]

    def arb_hash(self, n):
        return bytes.fromhex(self.r.call(self.c["arbSys"], calldata("arbBlockHash(uint256)", n))[2:])

    def pot_and_fastest(self):
        out = {"potWei": self.u(self.ladder, "potBalance()")[0], "fastestSeconds": {}}
        for bits in (144, 160, 176):
            if int(addr(self.u(self.ladder, "fastestSolver(uint256)", bits)[0]), 16):
                out["fastestSeconds"][str(bits)] = self.u(self.ladder, "fastestSeconds(uint256)", bits)[0]
        return out

    def bellwether(self):
        b = {"signal": self.signal(),
             "highestFallenBits": self.u(self.ladder, "highestFallenBits()")[0],
             "speedTestCount": self.u(self.ladder, "speedTestCount()")[0]}
        b.update(self.pot_and_fastest())
        b["fallenRungs"] = [i for i in range(self.c["rungCount"]) if self.rung(i)["k"]]
        return b

    def block_at(self, ts):
        """The first block with a timestamp at or after ts."""
        lo, hi = 1, self.r.head()
        if int(self.r.block(hi)["timestamp"], 16) < ts:
            return hi
        while lo < hi:
            mid = (lo + hi) // 2
            if int(self.r.block(mid)["timestamp"], 16) < ts:
                lo = mid + 1
            else:
                hi = mid
        return lo
