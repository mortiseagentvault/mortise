"""The operator's transactions: built here, signed offline by cast from the keystore, broadcast once per name."""
import os
import re
import subprocess
import time

from abi import keccak
from chain import RpcError, retry
from common import Stop, mask, private_file, say, utc_day

class Sender:
    """One transaction per name. The transaction is signed offline (cast mktx) and saved with its hash before it is
    broadcast, so a rerun rebroadcasts the same bytes or, if another transaction took its nonce, records it as dropped.
    A name whose nonce was saved but never signed was never broadcast, so its nonce is simply chosen again."""

    def __init__(self, cfg, rpc, store, url):
        self.c, self.r, self.s, self.url = cfg, rpc, store, url
        self.op = cfg["operator"]

    def _cast(self, args, rpc=False, timeout=120):
        env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": os.environ.get("HOME", "/root"),
               "FOUNDRY_DISABLE_NIGHTLY_WARNING": "1"}
        if rpc:
            env["ETH_RPC_URL"] = self.url
        r = subprocess.run([self.c["cast"], *args], capture_output=True, text=True, env=env, timeout=timeout)
        if r.returncode != 0:
            raise Stop(f"cast {args[0]} failed: {mask(r.stderr.strip())[-600:]}")
        return r.stdout.strip()

    def keystore_address(self):
        private_file(self.c["keystore"])
        a = self._cast(["wallet", "address", "--keystore", self.c["keystore"], "--password-file", self.c["passwordFile"]])
        return a.lower()

    def spent_today(self):
        day, seen, total = utc_day(), set(), 0
        for x in self.s.lines("tx.jsonl"):
            if x.get("day") == day and x["hash"] not in seen:
                seen.add(x["hash"])
                total += x["feeWei"]
        return total

    def simulate(self, to, data):
        try:
            self.r.call(to, data, "latest", frm=self.op)
            return None
        except RpcError as e:
            return str(e)

    def _fresh_nonce(self, st):
        """The next nonce, from a node that has seen this server's last mined transaction and nothing pending."""
        last = st.get("lastNonce", -1)
        for _ in range(60):
            latest, pending = self.r.nonce(self.op, "latest"), self.r.nonce(self.op, "pending")
            if latest > last and latest == pending:
                return latest
            time.sleep(0.5)
        raise Stop(f"the operator's nonce is not settled (last mined by this server {last}, node latest {latest}, "
                   f"pending {pending})")

    def _gas_price(self, urgent):
        gp = int(self.r.req("eth_gasPrice", []), 16)
        cap = self.c["maxUrgentGasPriceWei"] if urgent else self.c["maxGasPriceWei"]
        if 2 * gp > cap:
            raise Stop(f"gas price {gp} wei (paying up to {2 * gp}) is above the cap {cap}")
        return gp

    def _sign(self, rec, gp):
        raw = self._cast(["mktx", "--nonce", str(rec["nonce"]), "--gas-limit", str(rec["gasLimit"]),
                          "--gas-price", str(2 * gp), "--priority-gas-price", "0",
                          "--chain", str(self.c["chainId"]), "--keystore", self.c["keystore"],
                          "--password-file", self.c["passwordFile"], rec["to"], rec["data"]])
        if not re.fullmatch(r"0x[0-9a-f]+", raw):
            raise Stop("cast mktx gave no signed transaction")
        h = "0x" + keccak(bytes.fromhex(raw[2:])).hex()
        rec.setdefault("signed", []).append({"hash": h, "maxFeeWei": 2 * gp})
        rec.update(raw=raw, hash=h)

    def send(self, name, to, data, urgent=False):
        """Sends data to `to` once under `name`. Returns the receipt, or None when the transaction reverted or was
        dropped (its nonce taken by another transaction); the caller then tries under a new name. All transactions
        signed under one name share its nonce, so at most one of them is ever mined."""
        st = self.s.load()
        sends = st.setdefault("sends", {})
        rec = sends.get(name, {})
        if rec.get("done"):
            return retry(lambda: self.r.receipt(rec["hash"])) if rec.get("status") == "0x1" else None
        if not rec.get("raw"):
            gp = self._gas_price(urgent)
            if not urgent and self.spent_today() >= self.c["maxOperatorWeiPerDay"]:
                raise Stop(f"the operator already spent {self.spent_today()} wei today, the daily cap")
            gas = int(self.r.req("eth_estimateGas", [{"from": self.op, "to": to, "data": data}]), 16)
            rec = {"nonce": self._fresh_nonce(st), "to": to, "data": data, "urgent": urgent,
                   "gasLimit": gas * 5 // 4 + 20_000}
            sends[name] = rec
            self.s.save(st)
            if os.environ.get("TENNY_TEST_CRASH") == "after-nonce:" + name:
                raise SystemExit("test crash after the nonce was saved")
            self._sign(rec, gp)
            self.s.save(st)
            if os.environ.get("TENNY_TEST_CRASH") == "after-sign:" + name:
                raise SystemExit("test crash after signing, before the broadcast")
        r = self._wait(name, st, rec)
        if r is None:
            rec.update(done=True, status="dropped")
            self.s.save(st)
            say(f"  {name}: dropped, its nonce {rec['nonce']} was taken by another transaction")
            return None
        fee = int(r["gasUsed"], 16) * int(r["effectiveGasPrice"], 16)
        rec.update(done=True, status=r["status"], block=int(r["blockNumber"], 16), hash=r["transactionHash"])
        st["lastNonce"] = max(st.get("lastNonce", -1), rec["nonce"])
        self.s.save(st)
        self.s.append("tx.jsonl", {"day": utc_day(), "name": name, "hash": rec["hash"], "status": r["status"],
                                   "block": rec["block"], "gasUsed": int(r["gasUsed"], 16), "feeWei": fee})
        say(f"  {name}: {rec['hash']} block {rec['block']} status {r['status']}")
        return r if r["status"] == "0x1" else None

    def _broadcast(self, rec):
        """None when the node took the transaction (or already had it), else its refusal."""
        try:
            h = self.r.req("eth_sendRawTransaction", [rec["raw"]], tries=2)
            if h.lower() != rec["hash"]:
                raise Stop(f"the node returned hash {h}, expected {rec['hash']}")
            return None
        except RpcError as e:
            if re.search(r"already known|known transaction|alreadyknown", str(e), re.IGNORECASE):
                return None
            say(f"  broadcast of {rec['hash']} refused: {e}")
            return str(e)

    def _wait(self, name, st, rec):
        """The receipt of whichever transaction signed under this name was mined, or None once another transaction
        holds the nonce. A transaction the node keeps refusing for a minute is signed again at today's gas price."""
        refused = time.time() if self._broadcast(rec) else None
        t0 = last = time.time()
        taken = None
        while True:
            for s in rec["signed"]:
                r = self.r.receipt(s["hash"])
                if r and r.get("status"):
                    return r
            if self.r.nonce(self.op, "latest") > rec["nonce"]:
                taken = taken or time.time()
                if time.time() - taken > 15:  # give a lagging node time to show the receipt
                    return None
            elif time.time() - last > 20:
                err = self._broadcast(rec)
                last = time.time()
                refused = (refused or time.time()) if err else None
                if refused and time.time() - refused > 60:
                    gp = self._gas_price(rec.get("urgent", False))
                    if 2 * gp > rec["signed"][-1]["maxFeeWei"]:
                        self._sign(rec, gp)
                        self.s.save(st)
                        say(f"  {name}: signed again with the same nonce at a max fee of {2 * gp} wei")
                        refused = time.time() if self._broadcast(rec) else None
            if time.time() - t0 > self.c["receiptWaitSeconds"]:
                raise Stop(f"no receipt for {name} ({rec['hash']}) yet; a rerun keeps waiting for it")
            time.sleep(0.5)
