#!/usr/bin/env python3
"""Tenny's quantum exposure map of Robinhood Chain.

  exposure.py scan      read event logs since the cursor, re-read every right on chain, classify its holder and
                        write the day's aggregate to <stateDir>/exposure/<day>.json
  exposure.py summary   print the latest aggregate

Rights mapped:
  owner     the current owner() of every contract that ever emitted OwnershipTransferred (Ownable, Ownable2Step),
            ProxyAdmins and beacons included
  upgrade   transparent proxies (EIP-1967 admin slot), beacon proxies (owner of their beacon, counted per proxy)
            and UUPS proxies (EIP-1967 implementation slot set, upgraded by the proxy's own owner())
A right whose holder is the zero or dead address is renounced and not counted.

A holder is followed through Safes (signers, threshold, modules), TimelockControllers (proposers, executors and
admins) and ProxyAdmins (the admin of a transparent proxy, through its owner()), and ends in one class:
  exposed   ECDSA keys whose public key is already on chain can use the right alone
  key       ECDSA keys can use it alone, but at least one of the keys needed has not revealed its public key here
  pq        it needs a Mortise vault locked with post-quantum keys
  other     a contract this map does not follow (governor, custom multisig, role-based, a Safe module)
A key counts as exposed when its address has sent a transaction on Robinhood Chain. Public keys revealed in other
ways (signatures sent by others, other chains) are not counted yet, so the exposed numbers are a lower bound.

Only aggregate numbers leave this module. No address or project is ever written to the day's file.
"""
import fcntl
import json
import os
import re
import sqlite3
import sys
import time
import urllib.error
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # python3 -I leaves the script's folder out
from abi import addr, keccak, selector, topic, word  # noqa: E402
from chain import RATE_LIMITED, Rpc, RpcError  # noqa: E402
from common import SECRETS, Stop, load_config, mask, rpc_url, say, utc_day  # noqa: E402
from report import exposure_summary  # noqa: E402

ZERO = "0x" + "00" * 20
DEAD = {ZERO, "0x000000000000000000000000000000000000dead"}
MULTICALL3 = "0xca11bde05977b3631167028862be2a173976ca11"
T_OWNER = topic("OwnershipTransferred(address,address)")
T_ADMIN = topic("AdminChanged(address,address)")
T_BEACON = topic("BeaconUpgraded(address)")
T_IMPL = topic("Upgraded(address)")
T_ROLE = topic("RoleGranted(bytes32,address,address)")
SLOT_ADMIN = "0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103"
SLOT_IMPL = "0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc"
PROPOSER = "0x" + keccak(b"PROPOSER_ROLE").hex()
EXECUTOR = "0x" + keccak(b"EXECUTOR_ROLE").hex()
ADMIN_ROLE = "0x" + "00" * 32  # OpenZeppelin 5 timelocks
TL_ADMIN_ROLE = "0x" + keccak(b"TIMELOCK_ADMIN_ROLE").hex()  # OpenZeppelin 4 timelocks
SENTINEL = "0x0000000000000000000000000000000000000001"  # Safe module list start
RANK = {"exposed": 0, "key": 1, "other": 2, "pq": 3, "none": 4}  # lower is easier for an attacker
CLASSES = ("exposed", "key", "pq", "other")
CHECKS = ("lockV2Check", "lockV2CheckV2", "quantumCheck")
EXEC_ERROR = re.compile(r"out of gas|gas required exceeds|execution reverted|revert|invalid opcode|stack (under|over)"
                        r"flow|invalid jump", re.IGNORECASE)
CU = {"eth_getLogs": 75}  # Alchemy compute units per request; 26 for every other method used here
RATE_WAITS = (10, 20, 30, 60, 60)  # seconds to wait after each rate-limited answer before the run gives up


# ---------------------------------------------------------------- pacing, multicall3 and JSON-RPC batches

class Pacer:
    """Keeps this job under a compute-unit rate so the minute watch job keeps its share of the same RPC key."""

    def __init__(self, cu_per_second):
        self.rate, self.t, self.total = float(cu_per_second), time.monotonic(), 0

    def wait(self, cu):
        self.total += cu
        self.t = max(self.t, time.monotonic()) + cu / self.rate
        d = self.t - time.monotonic()
        if d > 0:
            time.sleep(d)


def _bytes_word(b):
    return len(b).to_bytes(32, "big") + b + b"\x00" * (-len(b) % 32)


def encode_aggregate3(calls):
    """aggregate3((address,bool,bytes)[]) with allowFailure true on every call."""
    n = len(calls)
    parts, off = [], 32 * n
    for target, data in calls:
        body = (int(target, 16).to_bytes(32, "big") + (1).to_bytes(32, "big") + (96).to_bytes(32, "big")
                + _bytes_word(bytes.fromhex(data[2:] if data.startswith("0x") else data)))
        parts.append((off, body))
        off += len(body)
    head = (32).to_bytes(32, "big") + n.to_bytes(32, "big") + b"".join(o.to_bytes(32, "big") for o, _ in parts)
    return "0x" + selector("aggregate3((address,bool,bytes)[])") + (head + b"".join(b for _, b in parts)).hex()


def decode_aggregate3(hexdata):
    """[(success, returnData bytes)] from aggregate3's (bool,bytes)[]."""
    b = bytes.fromhex(hexdata[2:])
    if len(b) < 64:
        return []
    u = lambda i: int.from_bytes(b[i:i + 32], "big")  # noqa: E731
    base = u(0)
    n = u(base)
    out = []
    for k in range(n):
        t = base + 32 + u(base + 32 + 32 * k)
        ok = u(t) != 0
        d = t + u(t + 32)
        out.append((ok, b[d + 32:d + 32 + u(d)]))
    return out


class Reader:
    """Batched reads: multicall3 for eth_call, JSON-RPC batches for code, nonce and storage. Any answer it cannot
    trust (a transport failure, a lasting rate limit, a short result) stops the run; a run never writes a map from
    missing reads."""

    def __init__(self, rpc, pacer, batch=300, rpc_batch=50):
        self.rpc, self.p, self.batch, self.rpc_batch = rpc, pacer, batch, rpc_batch

    def calls(self, calls, block="latest"):
        """[(ok, bytes)] for [(target, calldata)], in order. State is read at the newest block: the logs give the
        list of rights, the state read after them gives each right's holder, so no old state is ever needed."""
        out = []
        for i in range(0, len(calls), self.batch):
            out += self._calls(calls[i:i + self.batch], block)
        return out

    def _ask(self, calls, block):
        """The decoded answer, or the node's error. A rate limit is waited out a few times before the run stops."""
        for wait in RATE_WAITS + (None,):
            self.p.wait(26)
            try:
                return decode_aggregate3(self.rpc.req(
                    "eth_call", [{"to": MULTICALL3, "data": encode_aggregate3(calls)},
                                 block if isinstance(block, str) else hex(block)], tries=3, timeout=60)), None
            except RpcError as e:
                if not RATE_LIMITED.search(str(e)):
                    return None, e
                if wait is None:
                    raise Stop(f"the RPC kept rate-limiting eth_call: {e}")
                time.sleep(wait)

    def _calls(self, calls, block):
        if not calls:
            return []
        res, e = self._ask(calls, block)
        if e is not None:
            if not EXEC_ERROR.search(str(e)):
                raise Stop(f"eth_call failed: {e}")
            if len(calls) == 1:  # one call that burns all its gas: a failed call, nothing more
                return [(False, b"")]
            h = len(calls) // 2  # a call burned the batch's gas: ask each half on its own
            return self._calls(calls[:h], block) + self._calls(calls[h:], block)
        if len(res) != len(calls):
            raise Stop(f"multicall answered {len(res)} results for {len(calls)} calls at block {block}")
        return res

    def many(self, method, params_list):
        """Results of one method over many params, through JSON-RPC batches."""
        out = []
        for i in range(0, len(params_list), self.rpc_batch):
            out += self._batch(method, params_list[i:i + self.rpc_batch])
        return out

    def _batch(self, method, chunk):
        body = json.dumps([{"jsonrpc": "2.0", "id": k, "method": method, "params": p}
                           for k, p in enumerate(chunk)]).encode()
        last = None
        for attempt in range(7):
            self.p.wait(CU.get(method, 26) * len(chunk))
            try:
                req = urllib.request.Request(self.rpc.url, body,
                                             {"content-type": "application/json", "user-agent": "tenny/1"})
                with urllib.request.urlopen(req, timeout=60) as r:
                    j = json.loads(r.read())
            except urllib.error.HTTPError as e:
                last = f"HTTP {e.code}"
                time.sleep(min(30, 2 ** (attempt + 1)))
                continue
            except (urllib.error.URLError, TimeoutError, OSError, ValueError) as e:
                last = mask(e)
                time.sleep(min(30, 2 ** (attempt + 1)))
                continue
            if not isinstance(j, list) or len(j) != len(chunk):
                last = "the batch answer has the wrong shape"
                time.sleep(min(30, 2 ** (attempt + 1)))
                continue
            by = {x.get("id"): x for x in j if isinstance(x, dict)}
            errs = [by.get(k, {}).get("error") for k in range(len(chunk)) if "result" not in by.get(k, {})]
            if not errs:
                return [by[k]["result"] for k in range(len(chunk))]
            last = mask(json.dumps(errs[0]))[:300]
            if not any(RATE_LIMITED.search(json.dumps(e)) for e in errs):
                raise Stop(f"{method} answered an error: {last}")
            time.sleep(min(30, 2 ** (attempt + 1)))
        raise Stop(f"{method} batch failed after retries: {last}")


def clean(v):
    """An address from a 32-byte word, or None when its upper 12 bytes are not zero (a forged or packed word)."""
    return addr(v) if 0 <= v < (1 << 160) else None


def ret_addr(ok, b):
    return addr(int.from_bytes(b[:32], "big")) if ok and len(b) >= 32 and int.from_bytes(b[:12], "big") == 0 else None


def ret_uint(ok, b):
    return int.from_bytes(b[:32], "big") if ok and len(b) >= 32 else None


def ret_addrs(ok, b):
    """address[] return data (also the first member of (address[], ...)), or None."""
    if not ok or len(b) < 64:
        return None
    try:
        off = int.from_bytes(b[:32], "big")
        n = int.from_bytes(b[off:off + 32], "big")
        if n > 1000 or len(b) < off + 32 + 32 * n:
            return None
        out = [clean(int.from_bytes(b[off + 32 + 32 * i:off + 64 + 32 * i], "big")) for i in range(n)]
        return None if None in out else out
    except (ValueError, OverflowError):
        return None


def cd(sig, *args):
    return "0x" + selector(sig) + "".join(word(a) for a in args)


# ---------------------------------------------------------------- state and logs

SCHEMA = """
CREATE TABLE IF NOT EXISTS meta (k TEXT PRIMARY KEY, v TEXT);
CREATE TABLE IF NOT EXISTS owned (contract TEXT PRIMARY KEY, owner TEXT);
CREATE TABLE IF NOT EXISTS admin (proxy TEXT PRIMARY KEY, block INTEGER);
CREATE TABLE IF NOT EXISTS beaconp (proxy TEXT PRIMARY KEY, beacon TEXT);
CREATE TABLE IF NOT EXISTS impl (proxy TEXT PRIMARY KEY, block INTEGER);
CREATE TABLE IF NOT EXISTS slots (proxy TEXT, slot TEXT, value TEXT, block INTEGER, PRIMARY KEY (proxy, slot));
CREATE TABLE IF NOT EXISTS roles (timelock TEXT, role TEXT, account TEXT, PRIMARY KEY (timelock, role, account));
CREATE TABLE IF NOT EXISTS rolecur (timelock TEXT PRIMARY KEY, block INTEGER);
CREATE TABLE IF NOT EXISTS eoa (address TEXT PRIMARY KEY, exposed INTEGER);
CREATE TABLE IF NOT EXISTS iscontract (address TEXT PRIMARY KEY);
"""


SCHEMA_VERSION = 2


class Db:
    def __init__(self, path):
        if os.path.exists(path):
            c = sqlite3.connect(path)
            try:
                v = c.execute("SELECT v FROM meta WHERE k = 'schema'").fetchone()
            except sqlite3.Error:
                v = None
            c.close()
            if v is None or json.loads(v[0]) != SCHEMA_VERSION:  # another layout: kept aside, rebuilt from logs
                os.replace(path, f"{path}.old-{int(time.time())}")
                say("map database of another layout moved aside; it is rebuilt from the chain")
        self.c = sqlite3.connect(path)
        self.c.executescript(SCHEMA)
        self.put("schema", SCHEMA_VERSION)
        self.c.commit()

    def get(self, k, default=None):
        r = self.c.execute("SELECT v FROM meta WHERE k = ?", (k,)).fetchone()
        return json.loads(r[0]) if r else default

    def put(self, k, v):
        self.c.execute("INSERT OR REPLACE INTO meta (k, v) VALUES (?, ?)", (k, json.dumps(v)))


def apply_logs(db, logs):
    """Latest value per emitter, in chain order."""
    logs.sort(key=lambda x: (int(x["blockNumber"], 16), int(x["logIndex"], 16)))
    for lg in logs:
        t, a = lg["topics"], lg["address"].lower()
        if not t:
            continue
        blk = int(lg["blockNumber"], 16)
        if t[0] == T_OWNER and len(t) == 3:
            o = clean(int(t[2], 16))
            if o:
                db.c.execute("INSERT OR REPLACE INTO owned VALUES (?, ?)", (a, o))
        elif t[0] == T_ADMIN and len(t) == 1 and len(lg["data"]) >= 2 + 128:
            if clean(int(lg["data"][66:130], 16)):
                db.c.execute("INSERT OR REPLACE INTO admin VALUES (?, ?)", (a, blk))
        elif t[0] == T_BEACON and len(t) == 2:
            bc = clean(int(t[1], 16))
            if bc:
                db.c.execute("INSERT OR REPLACE INTO beaconp VALUES (?, ?)", (a, bc))
        elif t[0] == T_IMPL and len(t) == 2:
            db.c.execute("INSERT OR REPLACE INTO impl VALUES (?, ?)", (a, blk))


def fetch_logs(rpc, pacer, flt, frm, to, on_chunk, span, max_span=2_000_000, timeout=180):
    """Calls on_chunk(logs, last_block) for [frm, to] in adaptive ranges: the node's suggested range, its stated
    limit, or half after a refusal or a timeout; twice the span after a light range, but not past a span that
    failed until twenty ranges in a row have worked. Returns the span reached."""
    a, fails, ceil, good, limited = frm, 0, max_span, 0, 0
    while a <= to:
        b = min(to, a + span - 1)
        pacer.wait(CU["eth_getLogs"])
        try:
            logs = rpc.req("eth_getLogs", [dict(flt, fromBlock=hex(a), toBlock=hex(b))], tries=2, timeout=timeout)
        except RpcError as e:
            if RATE_LIMITED.search(str(e)):
                if limited >= len(RATE_WAITS):
                    raise Stop(f"the RPC kept rate-limiting eth_getLogs: {e}")
                time.sleep(RATE_WAITS[limited])
                limited += 1
                continue
            m = re.search(r"\[0x([0-9a-f]+), 0x([0-9a-f]+)\]", str(e))
            lim = re.search(r"only (\d+) are allowed|up to (?:a )?(\d+)[ -]block range", str(e))
            if m and int(m.group(2), 16) >= int(m.group(1), 16):
                span = max(1, min(span - 1, int(m.group(2), 16) - int(m.group(1), 16) + 1))
            elif lim:
                span = max(1, min(span // 2, int(lim.group(1) or lim.group(2))))
            elif span > 1:
                span //= 2
            else:
                raise Stop(f"eth_getLogs refused a single block: {e}")
            ceil, good = max(1, span), 0
            continue
        except Stop as e:  # timeouts and transport failures: a smaller range, a few times
            fails += 1
            if fails > 6 or span == 1:
                raise
            span = max(1, span // 2)
            ceil, good = span, 0
            say(f"  eth_getLogs {a}..{b} failed ({e}); trying {span} blocks")
            continue
        fails, good, limited = 0, good + 1, 0
        on_chunk(logs, b)
        if good >= 20:
            ceil, good = min(max_span, ceil * 2), 0
        if len(logs) < 2000:
            span = min(ceil, max_span, span * 2)
        a = b + 1
    return span


def scan_logs(rpc, pacer, db, to, say_every=600):
    """Ownership, admin, beacon and implementation logs from the cursor to `to`, each range committed with it."""
    st = {"n": 0, "t0": time.time(), "last": time.time()}

    def chunk(logs, b):
        apply_logs(db, logs)
        db.put("cursor", b)
        db.c.commit()
        st["n"] += len(logs)
        if time.time() - st["last"] > say_every:
            st["last"] = time.time()
            say(f"  logs to block {b} of {to}: {st['n']} read, {int(time.time() - st['t0'])} s")

    frm = db.get("cursor", -1) + 1
    if frm <= to:
        span = fetch_logs(rpc, pacer, {"topics": [[T_OWNER, T_ADMIN, T_BEACON, T_IMPL]]}, frm, to, chunk,
                          db.get("span", 200_000))
        db.put("span", span)
        db.c.commit()
    return st["n"]


def scan_roles(rpc, pacer, db, timelocks, to):
    """RoleGranted logs (proposer, executor, admin) of these timelocks, each from its own cursor to `to`."""
    cur = dict(db.c.execute("SELECT timelock, block FROM rolecur"))
    groups = {}
    for t in timelocks:
        frm = cur.get(t, -1) + 1
        if frm <= to:
            groups.setdefault(frm, []).append(t)
    for frm, ts in sorted(groups.items()):
        for i in range(0, len(ts), 50):
            part = ts[i:i + 50]

            def chunk(logs, b, part=part):
                for lg in logs:
                    acc = clean(int(lg["topics"][2], 16)) if len(lg["topics"]) >= 3 else None
                    if acc:
                        db.c.execute("INSERT OR IGNORE INTO roles VALUES (?, ?, ?)",
                                     (lg["address"].lower(), lg["topics"][1], acc))
                db.c.executemany("INSERT OR REPLACE INTO rolecur VALUES (?, ?)", [(t, b) for t in part])
                db.c.commit()

            fetch_logs(rpc, pacer, {"address": part, "topics": [T_ROLE, [PROPOSER, EXECUTOR, ADMIN_ROLE, TL_ADMIN_ROLE]]}, frm, to,
                       chunk, 2_000_000)


# ---------------------------------------------------------------- holders

class Classifier:
    """Follows a holder to its keys and returns one class, with what it passed through."""

    def __init__(self, cfg, rpc, pacer, reader, db, block, follow=()):
        self.cfg, self.rpc, self.p, self.r, self.db, self.block = cfg, rpc, pacer, reader, db, block
        self.follow = {a.lower() for a in follow}  # contracts whose owner() holds their power: ProxyAdmins
        self.info = {}  # address -> dict(kind, ...)
        self.memo = {}

    def load(self, addrs, max_levels=6):
        """Reads everything needed for these addresses and, level by level, for what they point to."""
        todo, level = {a.lower() for a in addrs} - set(self.info) - DEAD, 0
        while todo and level < max_levels:
            nxt = set()
            for a, inf in self._read(sorted(todo)).items():
                self.info[a] = inf
                nxt |= set(inf.get("next", []))
            self.db.c.commit()
            todo, level = nxt - set(self.info) - DEAD, level + 1

    def _in(self, sql, addrs):
        out = set()
        for i in range(0, len(addrs), 900):
            part = addrs[i:i + 900]
            out |= {r[0] for r in self.db.c.execute(sql % ",".join("?" * len(part)), part)}
        return out

    def _read(self, addrs):
        out = {}
        known = self._in("SELECT address FROM iscontract WHERE address IN (%s)", addrs)
        exposed = self._in("SELECT address FROM eoa WHERE exposed = 1 AND address IN (%s)", addrs)
        unknown = [a for a in addrs if a not in known and a not in exposed]
        codes = self.r.many("eth_getCode", [[a, "latest"] for a in unknown])
        eoas = []
        for a, code in zip(unknown, codes):
            if len(code) <= 2 or code.lower().startswith("0xef0100"):  # no code, or an EIP-7702 delegation
                eoas.append(a)
            else:
                self.db.c.execute("INSERT OR IGNORE INTO iscontract VALUES (?)", (a,))
                known.add(a)
        nonces = self.r.many("eth_getTransactionCount", [[a, "latest"] for a in eoas])
        for a, nc in zip(eoas, nonces):
            ex = int(nc, 16) > 0
            self.db.c.execute("INSERT OR REPLACE INTO eoa VALUES (?, ?)", (a, int(ex)))
            out[a] = {"kind": "eoa", "exposed": ex}
        for a in exposed:
            out[a] = {"kind": "eoa", "exposed": True}
        contracts = sorted(a for a in addrs if a in known)
        if contracts:
            out.update(self._contracts(contracts))
        return out

    def _contracts(self, cs):
        per = [(self.cfg[k], "isLocked(address)") for k in CHECKS]
        calls = []
        for a in cs:
            calls += [(t, cd(s, a)) for t, s in per]
            calls += [(a, cd("getThreshold()")), (a, cd("getOwners()")), (a, cd("PROPOSER_ROLE()")),
                      (a, cd("getMinDelay()")), (a, cd("owner()")),
                      (a, cd("getModulesPaginated(address,uint256)", SENTINEL, 1))]
        res = self.r.calls(calls)
        out, k, timelocks = {}, len(per) + 6, []
        for i, a in enumerate(cs):
            r = res[i * k:(i + 1) * k]
            locked = any(ok and len(b) >= 32 and int.from_bytes(b[:32], "big") == 1 for ok, b in r[:3])
            th, owners = ret_uint(*r[3]), ret_addrs(*r[4])
            prop, delay, own, mods = r[5], ret_uint(*r[6]), ret_addr(*r[7]), ret_addrs(*r[8])
            if locked:
                out[a] = {"kind": "pq"}
            elif th is not None and owners and 0 < th <= len(owners):
                out[a] = {"kind": "safe", "threshold": th, "owners": owners, "modules": bool(mods), "next": owners}
            elif prop[0] and prop[1][:32].hex() == PROPOSER[2:] and delay is not None:
                timelocks.append(a)
                out[a] = {"kind": "timelock"}
            elif a in self.follow and own and own in DEAD:
                out[a] = {"kind": "none"}  # a ProxyAdmin whose owner renounced: nobody can use it
            elif a in self.follow and own:
                out[a] = {"kind": "owned", "owner": own, "next": [own]}
            else:
                out[a] = {"kind": "other"}
        if timelocks:
            scan_roles(self.rpc, self.p, self.db, timelocks, self.block)
            for a in timelocks:
                cands = self.db.c.execute("SELECT role, account FROM roles WHERE timelock = ?", (a,)).fetchall()
                hits = self.r.calls([(a, cd("hasRole(bytes32,address)", int(role, 16), acc)) for role, acc in cands])
                have = [(role, acc) for (role, acc), h in zip(cands, hits) if ret_uint(*h) == 1]
                admins = [acc for role, acc in have if role in (ADMIN_ROLE, TL_ADMIN_ROLE) and acc != a
                          and acc not in DEAD]
                prop = sorted({acc for role, acc in have if role == PROPOSER} | set(admins))
                exe = sorted({acc for role, acc in have if role == EXECUTOR} | set(admins))
                out[a].update(proposers=prop, executors=exe, next=sorted(set(prop + exe) - DEAD))
        return out

    def cls(self, a):
        return self._cls(a.lower(), ())[:2]

    def _cls(self, a, path):
        """(class, via, cut): via holds 'safe' and 'timelock' passed through; cut marks a result shortened by a
        cycle, which is not remembered."""
        if a in self.memo:
            return self.memo[a]
        inf = self.info.get(a)
        if inf is None or a in path:
            return "other", frozenset(), a in path
        path = path + (a,)
        k, cut = inf["kind"], False
        if k == "eoa":
            c, via = ("exposed" if inf["exposed"] else "key"), frozenset()
        elif k in ("pq", "other", "none"):
            c, via = k, frozenset()
        elif k == "owned":
            c, via, cut = self._cls(inf["owner"].lower(), path)
        elif k == "safe":
            subs = sorted((self._cls(o.lower(), path) for o in inf["owners"]), key=lambda x: RANK[x[0]])
            c, via, _ = subs[inf["threshold"] - 1]
            cut = any(s[2] for s in subs)
            if inf.get("modules") and RANK[c] > RANK["other"]:
                c = "other"  # a module can act without the signers
            via = via | {"safe"}
        elif k == "timelock":
            props = [self._cls(p.lower(), path) for p in inf["proposers"]]
            if ZERO in inf["executors"]:
                exes = [("exposed", frozenset(), False)]  # the open executor role: anyone may execute
            else:
                exes = [self._cls(x.lower(), path) for x in inf["executors"]]
            cut = any(s[2] for s in props + exes)
            if not props or not exes:
                c, via = "other", frozenset()
            else:
                p = min(props, key=lambda x: RANK[x[0]])
                e = min(exes, key=lambda x: RANK[x[0]])
                c, via = max(p, e, key=lambda x: RANK[x[0]])[0], p[1] | e[1]
            via = via | {"timelock"}
        else:
            c, via = "other", frozenset()
        r = (c, frozenset(via), cut)
        if not cut:
            self.memo[a] = r
        return r


# ---------------------------------------------------------------- the day's map

SLOT_REFRESH = 5_000_000  # blocks, about a week: a cached proxy slot is read again at least this often


def slot_values(reader, db, rows, slot, head):
    """{proxy: slot value} for [(proxy, last event block)]. A cached value is used until the proxy emits a newer
    event or the value is a week old; OpenZeppelin proxies emit an event with every change of these slots."""
    cache = {p: (v, b) for p, v, b in db.c.execute("SELECT proxy, value, block FROM slots WHERE slot = ?", (slot,))}
    stale = [p for p, ev in rows if p not in cache or (ev or 0) > cache[p][1] or head - cache[p][1] > SLOT_REFRESH]
    vals = reader.many("eth_getStorageAt", [[p, slot, "latest"] for p in stale])
    db.c.executemany("INSERT OR REPLACE INTO slots VALUES (?, ?, ?, ?)", [(p, slot, v, head) for p, v in zip(stale, vals)])
    db.c.commit()
    out = {p: v for p, (v, _) in cache.items()}
    out.update(zip(stale, vals))
    return {p: out[p] for p, _ in rows}


def read_rights(cfg, reader, db, head):
    """([(right, holder or None, weight)], transparent proxy admins). None: the holder is unknown (other)."""
    rights = []
    owned = [r for r in db.c.execute("SELECT contract, owner FROM owned") if r[1] not in DEAD]
    res = reader.calls([(c, cd("owner()")) for c, _ in owned])
    owners = {}
    for (c, ev), (ok, b) in zip(owned, res):
        o = ret_addr(ok, b)
        owners[c] = o if o is not None else ev  # an owner() that does not answer: the last event's owner
    rights += [("owner", o, 1) for o in owners.values() if o not in DEAD]

    arows = list(db.c.execute("SELECT proxy, block FROM admin"))
    admins = set()
    for p, s in slot_values(reader, db, arows, SLOT_ADMIN, head).items():
        a = clean(int(s, 16)) if s else None
        if a and a not in DEAD:
            rights.append(("upgrade", a, 1))
            admins.add(a)

    per_beacon = {}
    for (b,) in db.c.execute("SELECT beacon FROM beaconp"):
        per_beacon[b] = per_beacon.get(b, 0) + 1
    beacons = sorted(per_beacon)
    for b, (ok, r) in zip(beacons, reader.calls([(b, cd("owner()")) for b in beacons])):
        o = ret_addr(ok, r)
        if o is None:
            rights.append(("upgrade", None, per_beacon[b]))  # a beacon without owner(): not followed
        elif o not in DEAD:
            rights.append(("upgrade", o, per_beacon[b]))

    skip = {p for p, _ in arows} | {r[0] for r in db.c.execute("SELECT proxy FROM beaconp")} | set(per_beacon)
    urows = [(p, b) for p, b in db.c.execute("SELECT proxy, block FROM impl") if p not in skip]
    live = [p for p, s in slot_values(reader, db, urows, SLOT_IMPL, head).items() if s and int(s, 16)]
    for p, (ok, r) in zip(live, reader.calls([(p, cd("owner()")) for p in live])):
        o = ret_addr(ok, r)
        if o is None:
            rights.append(("upgrade", None, 1))  # upgraded by something other than owner()
        elif o not in DEAD:
            rights.append(("upgrade", o, 1))
    return rights, admins


def aggregate(rights, cl):
    agg = {r: {c: 0 for c in CLASSES} for r in ("owner", "upgrade")}
    via = {r: {"safe": 0, "timelock": 0} for r in ("owner", "upgrade")}
    safes, timelocks, exposed_keys = {}, {}, set()
    for right, holder, w in rights:
        if holder is None:
            agg[right]["other"] += w
            continue
        c, v = cl.cls(holder)
        if c == "none":
            continue  # renounced: not a right any more
        agg[right][c] += w
        for x in v:
            via[right][x] += w
        inf = cl.info.get(holder.lower(), {})
        if inf.get("kind") == "safe":
            safes[holder.lower()] = c
        if inf.get("kind") == "timelock":
            timelocks[holder.lower()] = c
        if inf.get("kind") == "eoa" and inf.get("exposed"):
            exposed_keys.add(holder.lower())
    all_keys = sum(1 for s in safes if all(cl.info.get(o.lower(), {}).get("kind") == "eoa"
                                           for o in cl.info[s]["owners"]))
    return {"rights": agg, "through": via,
            "safes": {"holding": len(safes), "allSignersEcdsa": all_keys,
                      "exposedKeysMeetThreshold": sum(1 for c in safes.values() if c == "exposed")},
            "timelocks": {"holding": len(timelocks), "exposedPath": sum(1 for c in timelocks.values() if c == "exposed")},
            "exposedKeysHoldingDirectly": len(exposed_keys)}


def latest(root, before=None):
    """The newest readable day file, older than `before` if given."""
    if not os.path.isdir(root):
        return None
    days = sorted((x[:-5] for x in os.listdir(root) if re.fullmatch(r"\d{4}-\d{2}-\d{2}\.json", x)), reverse=True)
    for d in days:
        if before is not None and d >= before:
            continue
        try:
            with open(os.path.join(root, d + ".json")) as f:
                m = json.load(f)
            if isinstance(m, dict) and isinstance(m.get("rights"), dict):
                return m
        except (OSError, ValueError):
            pass
    return None


def scan(cfg, rpc, store_root):
    root = os.path.join(store_root, "exposure")
    os.makedirs(root, mode=0o700, exist_ok=True)
    lk = open(os.path.join(root, "run.lock"), "w")
    try:
        fcntl.flock(lk, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        raise Stop("another exposure scan is running")
    pacer = Pacer(cfg.get("exposureCuPerSecond", 300))
    db = Db(os.path.join(root, "map.sqlite"))
    to = rpc.head() - cfg["confirmBlocks"]
    t0 = time.time()
    n = scan_logs(rpc, pacer, db, to)
    say(f"logs read to block {to}: {n} new, {int(time.time() - t0)} s")
    reader = Reader(rpc, pacer)
    rights, admins = read_rights(cfg, reader, db, to)
    say(f"rights read: {len(rights)}, {int(time.time() - t0)} s")
    cl = Classifier(cfg, rpc, pacer, reader, db, rpc.head() - cfg["confirmBlocks"], follow=admins)
    cl.load({h for _, h, _ in rights if h})
    db.c.commit()
    out = aggregate(rights, cl)
    ts = int(rpc.req("eth_getBlockByNumber", [hex(to), False])["timestamp"], 16)
    day = utc_day(ts)
    prev = latest(root, before=day)
    out.update(day=day, block=to, blockTime=ts, lowerBound=True, seconds=int(time.time() - t0),
               computeUnits=pacer.total,
               previous={"day": prev["day"], "rights": prev["rights"]} if prev else None)
    tmp = os.path.join(root, day + ".json.tmp")
    with open(tmp, "w") as f:
        json.dump(out, f, indent=1, sort_keys=True)
    os.replace(tmp, os.path.join(root, day + ".json"))
    say(exposure_summary(out))
    return out


def main():
    if len(sys.argv) != 2 or sys.argv[1] not in ("scan", "summary"):
        sys.exit(__doc__)
    cfg = load_config()
    if sys.argv[1] == "summary":
        m = latest(os.path.join(cfg["stateDir"], "exposure"))
        print(exposure_summary(m) if m else "no exposure map yet")
        return
    try:
        url = rpc_url(cfg)
        SECRETS.extend([url, url.rsplit("/", 1)[-1]])
        rpc = Rpc(url)
        cid = int(rpc.req("eth_chainId", []), 16)
        if cid != cfg["chainId"]:
            raise Stop(f"the RPC answers as chain {cid}, not {cfg['chainId']}")
        scan(cfg, rpc, cfg["stateDir"])
    except Stop as e:
        say(f"STOPPED: {e}")
        sys.exit(1)


if __name__ == "__main__":
    main()
