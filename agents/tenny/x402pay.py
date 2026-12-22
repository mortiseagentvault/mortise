"""Paying an x402 seller from Tenny's vault with a one-time payer key.

The vault funds the payer key with exactly the price, the key signs the seller's USDG TransferWithAuthorization,
and the seller collects it. The key is a V3 keystore on this server: cast signs the digest from the keystore and
its password file, so no key is ever on a command line or in this process. The same key is used again for later
payments to the same seller, because a seller like Texel ties the credits and the rented machine to the wallet
that paid; a new payment is signed only once the last one is collected or has expired and the key holds nothing.

This module sends transactions through the agent lease, as the Bellwether jobs do, and keeps the key's last payment in the
same state file. Nothing here reads or writes the model, and no price is accepted above the caller's limit.
"""
import base64
import json
import math
import os
import time
import urllib.error
import urllib.request

from abi import addr, calldata, keccak, word, words
from common import Stop, mask, now, private_file, say, utc_day


def b32(v):
    """One ABI word as bytes; abi.word gives the same word as hex."""
    return bytes.fromhex(word(v))

USDG = "0x5fc5360d0400a0fd4f2af552add042d716f1d168"
NETWORKS = ("eip155:4663", "robinhood")
TRANSFER_WITH_AUTHORIZATION_TYPEHASH = keccak(
    b"TransferWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)"
)
# Sent with every request to a seller: Python's own default is refused by some sites' bot filters.
USER_AGENT = "Tenny/1.0 (+https://tenny.mortiseagentvault.xyz)"
MAX_WINDOW = 86400 - 60
PLAIN_CAP = 3600
SLACK = 300


def encode_execute(actions):
    """calldata for MortiseAgentLease.execute((address,bytes)[])."""
    head = b32(0x20) + b32(len(actions))
    offsets, bodies, pos = b"", b"", 0x20 * len(actions)
    for adapter, data in actions:
        padded = data + b"\x00" * (-len(data) % 32)
        body = b32(adapter) + b32(0x40) + b32(len(data)) + padded
        offsets += b32(pos)
        bodies += body
        pos += len(body)
    return "0x" + (keccak(b"execute((address,bytes)[])")[:4] + head + offsets + bodies).hex()


def encode_payer_action(a):
    """The X402PayerAdapter input: payer, to, value, limit, validAfter, validBefore, nonce, signature."""
    sig = bytes.fromhex(a["signature"][2:])
    return (b32(a["payer"]) + b32(a["to"]) + b32(a["value"]) + b32(a["limit"]) + b32(a["validAfter"])
            + b32(a["validBefore"]) + b32(a["nonce"]) + b32(0x100) + b32(len(sig)) + sig
            + b"\x00" * (-len(sig) % 32))


def payer_limit_market(payee, limit):
    """The Gate market of a one-time payer limit: (limit << 160) | payee."""
    if limit < 0 or limit >= 1 << 96:
        raise Stop("the limit per payment must fit 96 bits")
    return (limit << 160) | int(payee, 16)


def request(url, method="GET", body=None, headers=None, timeout=60):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("accept", "application/json")
    req.add_header("user-agent", USER_AGENT)
    if data is not None:
        req.add_header("content-type", "application/json")
    for k, v in (headers or {}).items():
        req.add_header(k, v)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, dict(r.headers), r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, dict(e.headers), e.read().decode("utf-8", "replace")
    except urllib.error.URLError as e:
        raise Stop(f"{method} {url} failed: {mask(str(e.reason))}")
    except OSError as e:  # a read timeout arrives as a bare TimeoutError, not a URLError
        raise Stop(f"{method} {url} failed: {mask(str(e))}")


def required_of(headers, body_text):
    """The seller's x402 requirements, from the PAYMENT-REQUIRED header or the body."""
    header = {k.lower(): v for k, v in headers.items()}.get("payment-required")
    if header:
        required = json.loads(base64.b64decode(header))
    else:
        try:
            required = json.loads(body_text)
        except ValueError:
            raise Stop("the 402 answer carries no x402 payment requirements")
    if not isinstance(required, dict) or not isinstance(required.get("accepts"), list):
        raise Stop("the 402 answer carries no x402 payment requirements")
    return required


def usdg_option(required):
    for a in required["accepts"]:
        if a.get("scheme") == "exact" and a.get("network") in NETWORKS and str(a.get("asset", "")).lower() == USDG:
            return a
    seen = ", ".join(f"{a.get('network')} {a.get('asset')}" for a in required["accepts"])
    raise Stop(f"the seller takes no USDG on Robinhood Chain: {seen}")


def seconds_of(v, default):
    """A seller's seconds field, as a number or a string, rounded up; `default` when it names none or a bad one."""
    try:
        n = float(v)
    except (TypeError, ValueError):
        return default
    if not n > 0 or n != n or n in (float("inf"), float("-inf")):
        return default
    return int(math.ceil(n))


def terms_of(option, chain_now, nonce):
    value = int(option.get("amount") or option.get("maxAmountRequired") or 0)
    if value <= 0:
        raise Stop("the seller's requirement names no amount")
    wall_now = int(time.time())
    earliest, latest = min(chain_now, wall_now), max(chain_now, wall_now)
    longest = MAX_WINDOW - (latest - chain_now)
    if longest < 60:
        raise Stop(f"this server's clock is {latest - chain_now} seconds ahead of the chain's; nothing was paid")
    min_valid = seconds_of((option.get("extra") or {}).get("minValidSeconds"), 0)
    timeout = seconds_of(option.get("maxTimeoutSeconds"), 300)
    if min_valid == 0:
        timeout = min(timeout, PLAIN_CAP)
    else:
        if min_valid + SLACK > longest:
            raise Stop(f"the seller asks for a payment valid {min_valid} seconds, longer than Mortise allows")
        timeout = max(timeout, min_valid + SLACK)
    timeout = min(max(timeout, 60), longest)
    return {"to": addr(int(option["payTo"], 16)), "value": value, "validAfter": earliest - 600,
            "validBefore": latest + timeout, "nonce": nonce}


class Payer:
    """Tenny's one-time payer key, its state and the payments it signs."""

    def __init__(self, cfg, rpc, store, sender, chain):
        self.c, self.r, self.s, self.sender, self.chain = cfg, rpc, store, sender, chain
        self.keystore = cfg["x402Keystore"]
        self.password = cfg["x402PasswordFile"]
        self._address = None
        self._domain = None

    # ---- the key

    def address(self):
        if self._address is None:
            private_file(self.keystore)
            private_file(self.password)
            self._address = self.sender._cast(
                ["wallet", "address", "--keystore", self.keystore, "--password-file", self.password]).lower()
        return self._address

    def sign(self, digest):
        out = self.sender._cast(["wallet", "sign", "--no-hash", digest, "--keystore", self.keystore,
                                 "--password-file", self.password])
        if len(out) != 132 or not out.startswith("0x"):
            raise Stop("cast wallet sign gave no 65-byte signature")
        return out

    # ---- chain reads

    def balance(self):
        return words(self.r.call(USDG, calldata("balanceOf(address)", self.address())))[0]

    def used(self, nonce):
        return bool(words(self.r.call(USDG, calldata("authorizationState(address,bytes32)", self.address(), nonce)))[0])

    def domain_separator(self):
        """USDG's EIP-712 domain, read once: the token holds it for the chain this server is on."""
        if self._domain is None:
            self._domain = self.r.call(USDG, calldata("DOMAIN_SEPARATOR()"))
        return self._domain

    def listed(self, payee, limit):
        market = payer_limit_market(payee, limit)
        return bool(words(self.r.call(self.c["gate"], calldata(
            "isMarket(address,address,bytes32)", self.c["vault"], self.c["x402PayerAdapter"], market)))[0])

    # ---- the key's last payment

    def spent_today(self):
        """USDG raw units the vault has paid sellers today, from every payment, finished run or not."""
        day, total = utc_day(), 0
        for x in self.s.lines("spend.jsonl"):
            if x.get("day") == day:
                total += int(x.get("usdg", 0))
        return total

    def last(self):
        return self.s.load().get("x402Last")

    def set_last(self, rec):
        st = self.s.load()
        st["x402Last"] = rec
        self.s.save(st)

    def closed(self):
        """Whether the key's last payment can no longer be collected, so the key may be funded or refunded."""
        last = self.last()
        if not last:
            return True
        if self.used(last["nonce"]):
            return True
        return int(self.r.block(self.r.head())["timestamp"], 16) >= last["validBefore"]

    # ---- paying

    def digest(self, t):
        struct_hash = keccak(TRANSFER_WITH_AUTHORIZATION_TYPEHASH + b32(self.address()) + b32(t["to"])
                             + b32(t["value"]) + b32(t["validAfter"]) + b32(t["validBefore"])
                             + bytes.fromhex(t["nonce"][2:]))
        return "0x" + keccak(b"\x19\x01" + bytes.fromhex(self.domain_separator()[2:]) + struct_hash).hex()

    def preflight(self, limit=None):
        """Everything that can be checked before the seller is even asked: the owner's listing, the key's last
        payment and that the key holds nothing. Read first, so the seller's short window is not spent on reads."""
        limit = self.c["x402LimitUsdg"] if limit is None else limit
        if not self.listed(self.c["x402Seller"], limit):
            raise Stop(f"the owner has not listed {self.c['x402Seller']} with the limit {limit} per payment")
        if not self.closed():
            raise Stop("the payer key's last payment can still be collected; this one waits")
        if self.balance() != 0:
            raise Stop(f"the payer key {self.address()} still holds USDG; refund it first")
        self.domain_separator()  # read once here, so signing later costs no call
        return limit

    def fund(self, t, max_value=None, name=None, checked=False):
        """Checks the terms against what the owner listed and this job may pay, signs them with the payer key and
        has the vault fund exactly the price at the key. Nothing is signed before every check has passed."""
        cap = max_value if max_value is not None else self.c["x402MaxPaymentUsdg"]
        if t["value"] > cap:
            raise Stop(f"the price {t['value']} is above the {cap} USDG raw units this job may pay")
        if t["to"].lower() != self.c["x402Seller"].lower():
            raise Stop(f"the seller asks to be paid at {t['to']}, not the listed seller {self.c['x402Seller']}")
        limit = self.c["x402LimitUsdg"]
        if limit < t["value"]:
            raise Stop(f"the price {t['value']} is above the limit {limit} the owner listed for this seller")
        if not checked:
            self.preflight(limit)
        spent = self.spent_today()
        if spent + t["value"] > self.c["gpuDailyUsdg"]:
            raise Stop(f"today's budget does not cover {t['value']} more USDG raw units "
                       f"({spent} of {self.c['gpuDailyUsdg']} already paid)")
        left = t["validBefore"] - int(time.time())
        if left < self.c["x402MinWindowSeconds"]:
            raise Stop(f"the payment would be open only {left} more seconds, too few for the vault to fund it "
                       f"and the seller to collect it; nothing was paid")
        payment = dict(t, payer=self.address(), limit=limit, signature=self.sign(self.digest(t)))
        self.set_last({"nonce": t["nonce"], "validBefore": t["validBefore"]})
        data = encode_execute([(self.c["x402PayerAdapter"], encode_payer_action(payment))])
        receipt = self.sender.send(name or f"x402:{t['nonce'][:18]}", self.c["lease"], data)
        if receipt is None:
            raise Stop("funding the payment did not go through; nothing was paid")
        # Written down before anything else can fail: this is the money that left the vault today.
        self.s.append("spend.jsonl", {"day": utc_day(), "at": now(), "usdg": t["value"], "to": t["to"],
                                      "nonce": t["nonce"], "fundingTx": receipt["transactionHash"]})
        say(f"  funded {t['value']} USDG at the payer key, tx {receipt['transactionHash']}")
        return payment, receipt

    def pay(self, url, method="POST", body=None, headers=None, max_value=None, name=None):
        """Asks the seller, funds the payment from the vault and asks again with it. Returns the seller's answer
        and the payment. Raises Stop before any money moves when anything does not check out."""
        self.preflight()
        chain_now = int(self.r.block(self.r.head())["timestamp"], 16)
        status, head, text = request(url, method, body, headers)
        if status != 402:
            raise Stop(f"expected a 402 answer from {url}, got {status}: {text[:300]}")
        required = required_of(head, text)
        option = usdg_option(required)
        t = terms_of(option, chain_now, "0x" + os.urandom(32).hex())
        payment, receipt = self.fund(t, max_value=max_value, name=name, checked=True)
        paid_headers = dict(headers or {})
        paid_headers.update(self.header(required, option, payment))
        # A facilitator whose node is a few blocks behind may not see the funding yet; the authorization settles
        # at most once, so asking again cannot pay twice.
        status, head2, text2, collected = None, None, "", False
        for wait in (0, 1, 2, 4, None):
            if wait:
                time.sleep(wait)
            try:
                status, head2, text2 = request(url, method, body, paid_headers)
            except Stop as e:
                say(f"  the seller did not answer: {mask(str(e))[:200]}")
                status, head2, text2 = 0, {}, ""
            collected = self.used(payment["nonce"])
            if status not in (402, 0) or collected or wait is None:
                break
            if t["validBefore"] - int(time.time()) < 15:
                break
        return {"status": status, "headers": head2 or {}, "body": text2, "collected": collected,
                "payment": payment, "fundingTx": receipt["transactionHash"]}

    @staticmethod
    def header(required, option, p):
        payload = {"authorization": {"from": p["payer"], "to": p["to"], "value": str(p["value"]),
                                     "validAfter": str(p["validAfter"]), "validBefore": str(p["validBefore"]),
                                     "nonce": p["nonce"]},
                   "signature": p["signature"]}
        if required.get("x402Version") == 1:
            body = {"x402Version": 1, "scheme": "exact", "network": option["network"], "payload": payload}
            return {"X-PAYMENT": base64.b64encode(json.dumps(body).encode()).decode()}
        body = {"x402Version": required.get("x402Version", 2), "payload": payload,
                "resource": required.get("resource"), "accepted": option}
        if required.get("extensions"):
            body["extensions"] = required["extensions"]
        return {"PAYMENT-SIGNATURE": base64.b64encode(json.dumps(body).encode()).decode()}

    def refund(self, name=None):
        """Sends everything the payer key holds back to the vault, once its last payment is closed."""
        balance = self.balance()
        if balance == 0:
            return None
        if not self.closed():
            raise Stop("the payer key's last payment can still be collected; refund it after it closes")
        now = int(self.r.block(self.r.head())["timestamp"], 16)
        nonce = "0x" + os.urandom(32).hex()
        t = {"to": self.c["vault"], "value": balance, "validAfter": now - 600, "validBefore": now + 600,
             "nonce": nonce}
        signature = self.sign(self.digest(t))
        self.set_last({"nonce": nonce, "validBefore": t["validBefore"]})
        sig = bytes.fromhex(signature[2:])
        data = "0x" + (keccak(b"transferWithAuthorization(address,address,uint256,uint256,uint256,bytes32,bytes)")[:4]
                       + b32(self.address()) + b32(t["to"]) + b32(t["value"]) + b32(t["validAfter"])
                       + b32(t["validBefore"]) + bytes.fromhex(nonce[2:]) + b32(0xE0) + b32(len(sig)) + sig
                       + b"\x00" * (-len(sig) % 32)).hex()
        receipt = self.sender.send(name or f"refund:{nonce[:18]}", USDG, data)
        if receipt is None:
            raise Stop("the refund did not go through")
        return {"value": balance, "transactionHash": receipt["transactionHash"]}
