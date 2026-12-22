"""What Tenny's API serves: its report and map files as published fields, and live chain reads with a cache and
an RPC budget of their own."""
import json
import os
import re
import threading
import time

import exposure
from chain import Chain, Rpc
from common import Stop, mask, say

DAY_RE = re.compile(r"\d{4}-\d{2}-\d{2}")


def now():
    return time.time()


class Busy(Exception):
    pass


class Files:
    def __init__(self, cfg):
        self.root = cfg["stateDir"]

    def days(self, sub, name):
        d = os.path.join(self.root, sub)
        if not os.path.isdir(d):
            return []
        if sub == "reports":
            return sorted(x for x in os.listdir(d) if DAY_RE.fullmatch(x) and os.path.exists(os.path.join(d, x, name)))
        return sorted(x[:-5] for x in os.listdir(d) if DAY_RE.fullmatch(x[:-5]) and x.endswith(".json"))

    def report(self, day):
        d = os.path.join(self.root, "reports", day)
        out = {"day": day}
        try:
            with open(os.path.join(d, "report.txt")) as f:
                out["text"] = f.read()
            with open(os.path.join(d, "facts.json")) as f:
                out["facts"] = json.load(f)
        except (OSError, ValueError):
            return None
        try:
            with open(os.path.join(d, "model.json")) as f:
                m = json.load(f)
            out["summary"] = m.get("text")
            out["model"] = m.get("model")
        except (OSError, ValueError):
            out["summary"], out["model"] = None, None
        try:
            public_report(out, "https://x/")  # a report the API cannot serve whole is not served at all
        except (KeyError, TypeError, ValueError, AttributeError, IndexError, OverflowError):
            return None
        return out

    def latest_report(self):
        for day in reversed(self.days("reports", "report.txt")):
            r = self.report(day)
            if r:
                return r
        return None

    def exposure(self, day=None):
        root = os.path.join(self.root, "exposure")
        if day is None:
            m = exposure.latest(root)
        else:
            try:
                with open(os.path.join(root, day + ".json")) as f:
                    m = json.load(f)
            except (OSError, ValueError):
                return None
        if not (isinstance(m, dict) and isinstance(m.get("rights"), dict) and isinstance(m.get("day"), str)):
            return None
        try:
            public_exposure(m)
        except (KeyError, TypeError, ValueError, AttributeError, IndexError, OverflowError):
            return None
        return m


def public_report(r, explorer):
    """A report without anything that is not Tenny's own public work."""
    f = r["facts"]
    tx = explorer.rstrip("/") + "/tx/"
    tests = [{"bits": t["bits"], "id": t.get("id"), "status": t["status"],
              "openTx": tx + t["openTx"] if t.get("openTx") else None,
              "sealTx": tx + t["sealTx"] if t.get("sealTx") else None} for t in f.get("testsToday", [])]
    b = f.get("bellwether", {})
    return {"day": r["day"], "summary": r.get("summary"), "model": r.get("model"), "text": r["text"],
            "readAtBlock": f.get("headBlock"), "readAt": f.get("readAt"),
            "bellwether": {"signal": b.get("signal"), "highestFallenBits": b.get("highestFallenBits"),
                           "fallenRungs": len(b.get("fallenRungs", [])), "speedTestCount": b.get("speedTestCount"),
                           "researchPotWei": str(b.get("potWei")) if b.get("potWei") is not None else None},
            "speedTests": tests,
            "answerWindowsClosed": f.get("answerWindowsClosed", []),
            "distribute": [{"claimedWei": str(d["claimedWei"]), "toPotWei": str(d["toPotWei"]), "tx": tx + d["tx"]}
                           for d in f.get("distribute", [])],
            "pausesSent": [{"vault": e.get("vault"), "tx": tx + e["tx"]} for e in f.get("triggersToday", [])
                           if e.get("tx")],
            "warnings": [public_warning(w) for w in f.get("warnings", [])]}


def public_exposure(m):
    """The exposure map's published fields: totals only."""
    def rights(r):
        return {k: {c: int(r.get(k, {}).get(c, 0)) for c in exposure.CLASSES} for k in ("owner", "upgrade")}
    out = {"day": m.get("day"), "block": m.get("block"), "blockTime": m.get("blockTime"), "lowerBound": True,
           "rights": rights(m["rights"]),
           "through": {k: {v: int((m.get("through") or {}).get(k, {}).get(v, 0)) for v in ("safe", "timelock")}
                       for k in ("owner", "upgrade")},
           "safes": {k: int((m.get("safes") or {}).get(k, 0)) for k in
                     ("holding", "allSignersEcdsa", "exposedKeysMeetThreshold")},
           "timelocks": {k: int((m.get("timelocks") or {}).get(k, 0)) for k in ("holding", "exposedPath")},
           "exposedKeysHoldingDirectly": int(m.get("exposedKeysHoldingDirectly", 0)),
           "previous": None}
    p = m.get("previous")
    if isinstance(p, dict) and isinstance(p.get("rights"), dict):
        out["previous"] = {"day": p.get("day"), "rights": rights(p["rights"])}
    return out


def public_warning(w):
    """A report warning as a public sentence: what stands, never an instruction to the reader."""
    w = str(w)
    m = re.match(r"lease ends in ([\d.]+) days", w)
    if m:
        return f"Tenny's lease has {m.group(1)} days left"
    if w.startswith("Tenny's lease is not live"):
        return "Tenny's lease is not live"
    if w.startswith("operator holds"):
        return "Tenny's operator is low on gas"
    if w.startswith("Tenny's vault is paused"):
        return "Tenny's vault is paused"
    return "one other warning in the full report"


class ApiRpc(Rpc):
    """The API's own RPC: short timeouts and few tries, so one request never hangs on a slow node, and a token bucket
    shared by every request, so the public cannot spend more than apiRpcPerSecond calls on it."""

    def __init__(self, url, per_second, burst=None):
        super().__init__(url)
        self.rate = float(per_second)
        self.burst = float(burst or per_second)
        self.tokens = self.burst
        self.at = time.monotonic()
        self.lk = threading.Lock()

    def req(self, method, params, tries=2, timeout=8):
        with self.lk:
            t = time.monotonic()
            self.tokens = min(self.burst, self.tokens + (t - self.at) * self.rate)
            self.at = t
            if self.tokens < 1:
                raise Busy("Tenny's reads of the chain are busy; try again in a few seconds")
            self.tokens -= 1
        return super().req(method, params, tries=tries, timeout=timeout)


class Live:
    """Live reads. Tenny's own status and the vault checks of the public draw on separate RPC budgets, so checks of
    many addresses never starve the status or Ask."""

    def __init__(self, cfg, rpc, raeto, vault_rpc=None):
        self.c, self.r, self.raeto = cfg, rpc, raeto
        self.vr = vault_rpc or rpc
        self.ch = Chain(cfg, rpc)
        self.vch = Chain(cfg, self.vr)
        self.lock = threading.Lock()
        self.cache = {}
        self.inflight = {}

    def fresh(self, key):
        with self.lock:
            hit = self.cache.get(key)
            return bool(hit and now() - hit[0] < hit[2])

    def cached(self, key, ttl, fn):
        """One read per key at a time: requests that miss together wait for that read and share its value or its
        error; none of them reads again."""
        with self.lock:
            hit = self.cache.get(key)
            if hit and now() - hit[0] < hit[2]:
                return hit[1]
            job = self.inflight.get(key)
            mine = job is None
            if mine:
                job = self.inflight[key] = {"done": threading.Event(), "value": None, "error": None}
        if not mine:
            if not job["done"].wait(30):
                raise Busy("Tenny's reads of the chain are busy; try again in a few seconds")
            if job["error"] is not None:
                raise job["error"]
            return job["value"]
        try:
            v = fn()
            t = ttl(v) if callable(ttl) else ttl
            with self.lock:
                self.cache[key] = (now(), v, t)
                if len(self.cache) > 5000:  # vault checks of many addresses: keep the newest
                    for k in sorted(self.cache, key=lambda x: self.cache[x][0])[:1000]:
                        del self.cache[k]
            job["value"] = v
            return v
        except BaseException as e:
            job["error"] = e
            raise
        finally:
            with self.lock:
                self.inflight.pop(key, None)
            job["done"].set()

    def status(self):
        def read():
            c, ch = self.c, self.ch
            blk = self.r.block("latest")
            until = ch.u(c["lease"], "leaseUntil()")[0]
            t = int(blk["timestamp"], 16)
            return {"block": int(blk["number"], 16), "blockTime": t,
                    "bellwetherSignal": ch.signal(),
                    "bellwether": {"highestFallenBits": ch.u(c["ladder"], "highestFallenBits()")[0],
                                   "speedTestCount": ch.u(c["ladder"], "speedTestCount()")[0],
                                   "researchPotWei": str(ch.u(c["ladder"], "potBalance()")[0])},
                    "operator": {"address": c["operator"], "balanceWei": str(self.r.balance(c["operator"]))},
                    "vault": {"address": c["vault"], "paused": bool(ch.u(c["gate"], "isPaused(address)", c["vault"])[0])},
                    "lease": {"address": c["lease"], "live": bool(ch.u(c["lease"], "isLive()")[0]), "until": until,
                              "daysLeft": round(max(0, until - t) / 86400, 1)}}
        return self.cached("status", 30, read)

    def credit(self):
        def read():
            try:
                me = self.raeto.me()
                bal = me.get("balance_usd", (me.get("account") or {}).get("balance_usd"))
                return {"balanceUsd": float(bal) if bal is not None else None}
            except (Stop, ValueError, TypeError, AttributeError) as e:
                say(f"Raeto credit read failed: {mask(e)[:200]}")
                return {"balanceUsd": None, "error": "the credit could not be read"}
        return self.cached("credit", lambda v: 60 if v.get("error") else 600, read)

    def vault(self, a, own=False):
        """The vault check of `a`. Tenny's own reads (own=True) draw on the status budget, the public's on theirs."""
        a = a.lower()

        def read():
            ch, r, c = (self.ch, self.r, self.c) if own else (self.vch, self.vr, self.c)
            code = r.req("eth_getCode", [a, "latest"]).lower()
            if len(code) <= 2 or code.startswith("0xef0100"):
                delegated = code.startswith("0xef0100")
                return {"address": a, "isContract": False, "delegated": delegated, "lockedPostQuantum": False,
                        "bellwetherLevel": 0, "paused": False,
                        "note": "a key that delegates to contract code (EIP-7702), not a vault" if delegated else
                                "no contract code on Robinhood Chain now"}
            locked = any(ch.u(c[k], "isLocked(address)", a)[0] == 1 for k in exposure.CHECKS)
            return {"address": a, "isContract": True, "delegated": False, "lockedPostQuantum": locked,
                    "bellwetherLevel": ch.u(c["guard"], "levelOf(address)", a)[0],
                    "paused": bool(ch.u(c["gate"], "isPaused(address)", a)[0]),
                    "note": "locked with post-quantum keys" if locked else "not a vault locked with post-quantum keys"}
        # code can appear at any block (a vault deployed later, a key delegating), and a lock or pause can change
        return self.cached(("own:" if own else "vault:") + a, 60, read)
