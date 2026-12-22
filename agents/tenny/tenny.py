#!/usr/bin/env python3
"""Tenny, the agent of Mortise on Robinhood Chain: its Bellwether jobs.

  tenny.py check    read-only preflight: config, files, chain, contracts, keystore, Raeto account
  tenny.py watch    Bellwether events and signal; trigger opted-in vaults once canTrigger and a simulation pass
  tenny.py daily    open and seal speed tests of 144, 160 and 176 bits, read the chain, write facts and the report
  tenny.py status   print the latest report

Transactions are built by this code only, to three functions: openTest and sealTest on the ladder, trigger on the
guard; cast signs them offline from the keystore and its password file, and this code broadcasts them. The model
writes words and nothing else; every number in a report comes from the chain. No key, password or RPC URL is ever
on a command line: cast gets file paths only, the Raeto key goes in a request header.
"""
import json
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # python3 -I leaves the script's folder out

from abi import addr, calldata, keccak, selector, topic, word, words  # noqa: E402
from chain import Chain, Rpc  # noqa: E402
from common import SECRETS, Stop, load_config, lock, mask, private_file, rpc_url, say, Store, utc_day  # noqa: E402
from raeto import Raeto  # noqa: E402
from report import exposure_text, facts, facts_text, links, write_report  # noqa: E402
from sender import Sender  # noqa: E402

# ---------------------------------------------------------------- speed-test point, as BellwetherLadder.sealTest

SPEED_TAG = keccak(b"bellwether.speed")


def sqrt_mod(a, p):
    """Tonelli-Shanks; a is a nonzero square mod the odd prime p."""
    if p % 4 == 3:
        return pow(a, (p + 1) // 4, p)
    q, s = p - 1, 0
    while q % 2 == 0:
        q //= 2
        s += 1
    z = 2
    while pow(z, (p - 1) // 2, p) != p - 1:
        z += 1
    m, c, t, r = s, pow(z, q, p), pow(a, q, p), pow(a, (q + 1) // 2, p)
    while t != 1:
        i, t2 = 0, t
        while t2 != 1:
            t2 = t2 * t2 % p
            i += 1
        b = pow(c, 1 << (m - i - 1), p)
        m, c, t, r = i, b * b % p, t * b * b % p, r * b % p
    return r


def seal_point(primes, ladder, test_id, bits, block_hash):
    """The curve index, x, the y to send and the y the ladder keeps, for a seed block's hash."""
    seed = int.from_bytes(keccak(SPEED_TAG + bytes.fromhex(word(ladder) + word(test_id)) + block_hash), "big")
    curve = seed % 8
    p = int(primes[str(bits)][str(curve)])
    h, d = seed % p, 0
    while True:
        x = (h + d) % p
        rhs = (x * x * x + 7) % p
        if pow(rhs, (p - 1) // 2, p) == 1:
            break
        d += 1
    y = sqrt_mod(rhs, p)
    if y * y % p != rhs:
        raise RuntimeError("square root failed")
    return curve, x, y, (p - y if y > (p - 1) // 2 else y)


EXPIRED = "0x" + selector("Expired()")


# ---------------------------------------------------------------- watch: events, triggers, pot

LADDER_EVENTS = {topic("RungFell(uint256,uint256,uint256,address,uint64)"): "RungFell",
                 topic("TestPassed(uint256,uint256,address,uint64)"): "TestPassed",
                 topic("TestOpened(uint256,uint256,uint64)"): "TestOpened",
                 topic("TestSealed(uint256,uint256,uint256,uint256)"): "TestSealed"}
GUARD_EVENTS = {topic("LevelSet(address,uint8)"): "LevelSet",
                topic("Triggered(address,uint8)"): "Triggered"}


def update_events(cfg, rpc, store):
    """Records ladder and guard events up to a few blocks behind the head, and keeps each vault's Bellwether level."""
    st = store.load()
    head = rpc.head() - cfg["confirmBlocks"]
    frm = st.get("watchCursor", cfg["fromBlock"]) + 1
    if frm <= head:
        found = []
        for address, names in ((cfg["ladder"], LADDER_EVENTS), (cfg["guard"], GUARD_EVENTS)):
            for lg in rpc.logs(address, [list(names)], frm, head):
                found.append((int(lg["blockNumber"], 16), int(lg["logIndex"], 16), names[lg["topics"][0]], lg))
        levels = st.setdefault("levels", {})
        for blk, _, name, lg in sorted(found, key=lambda x: (x[0], x[1])):
            rec = {"block": blk, "event": name, "tx": lg["transactionHash"]}
            if name == "LevelSet":
                v = addr(int(lg["topics"][1], 16))
                levels[v] = words(lg["data"])[0]
                rec.update(vault=v, level=levels[v])
            elif name == "Triggered":
                rec.update(vault=addr(int(lg["topics"][1], 16)), signal=words(lg["data"])[0])
            else:
                rec["id"] = int(lg["topics"][1], 16)
            store.append("events.jsonl", rec)
        st["watchCursor"] = head
        store.save(st)
    return st, head


def watch(cfg, rpc, store, sender):
    ch = Chain(cfg, rpc)
    st, head = update_events(cfg, rpc, store)
    sig = ch.signal()
    snap = ch.pot_and_fastest()
    if sig != st.get("lastSignal") or snap != st.get("lastPot"):
        if sig != st.get("lastSignal"):
            store.append("events.jsonl", {"block": head, "event": "Signal", "signal": sig, "was": st.get("lastSignal")})
            say(f"signal {st.get('lastSignal')} -> {sig}")
        if snap != st.get("lastPot"):
            store.append("events.jsonl", dict(snap, block=head, event="PotOrFastest"))
        st = store.load()
        st.update(lastSignal=sig, lastPot=snap)
        store.save(st)
    if sig == 0:
        return 0
    sent = failed = 0
    for v, lvl in sorted(st.get("levels", {}).items()):
        try:
            if lvl == 0 or not ch.u(cfg["guard"], "canTrigger(address)", v)[0]:
                continue
            data = calldata("trigger(address)", v)
            err = sender.simulate(cfg["guard"], data)
            cur = store.load()  # a trigger sent earlier in this loop saved its record: never write an older copy
            if err:
                seen = cur.setdefault("simFailed", {})
                if not seen.get(f"{v}-{sig}"):
                    seen[f"{v}-{sig}"] = True
                    store.save(cur)
                    store.append("events.jsonl", {"block": head, "event": "TriggerSimulationFailed", "vault": v,
                                                  "error": err})
                    say(f"trigger {v}: simulation failed, not sent: {err}")
                continue
            key = f"{v}-{sig}"
            n = cur.get("triggerAttempts", {}).get(key, 0)  # attempts that reverted or were dropped on chain
            if n >= cfg["triggerAttempts"]:
                continue
            r = sender.send(f"trigger-{v}-{sig}-{n + 1}", cfg["guard"], data, urgent=True)  # a Stop reuses the name
            if r is None:
                cur = store.load()
                cur.setdefault("triggerAttempts", {})[key] = n + 1
                store.save(cur)
            paused = ch.u(cfg["gate"], "isPaused(address)", v)[0]
            store.append("events.jsonl", {"block": head, "event": "TriggerSent", "vault": v, "signal": sig,
                                          "ok": bool(r), "paused": bool(paused),
                                          "tx": r["transactionHash"] if r else None})
            sent += 1
        except Stop as e:
            failed += 1
            say(f"trigger {v}: STOPPED: {e}")
    if failed:
        raise Stop(f"{failed} vault(s) could not be handled this minute")
    return sent


# ---------------------------------------------------------------- daily: speed tests

def open_and_seal(cfg, rpc, store, sender, bits, day):
    ch = Chain(cfg, rpc)
    st = store.load()
    slot = st.setdefault("days", {}).setdefault(day, {}).setdefault(str(bits), {"attempts": []})
    store.save(st)
    if slot.get("sealedId"):
        return slot

    def reload():
        s = store.load()
        sl = s["days"][day][str(bits)]
        return s, sl, sl["attempts"][-1]

    while True:
        att = slot["attempts"][-1] if slot["attempts"] else None
        if att is None or att.get("status") in ("missed", "reverted"):
            if len(slot["attempts"]) >= cfg["attemptsPerSize"]:
                say(f"{bits} bits: no attempt left today")
                return slot
            slot["attempts"].append({"n": len(slot["attempts"]) + 1})
            store.save(st)
            att = slot["attempts"][-1]
        if "id" not in att:
            r = sender.send(f"open-{day}-{bits}-{att['n']}", cfg["ladder"], calldata("openTest(uint256)", bits))
            st, slot, att = reload()
            if r is None:
                att["status"] = "reverted"
                store.save(st)
                continue
            ids = [int(lg["topics"][1], 16) for lg in r["logs"]
                   if lg["address"].lower() == cfg["ladder"].lower()
                   and lg["topics"][0] == topic("TestOpened(uint256,uint256,uint64)")]
            if len(ids) != 1:
                raise Stop(f"no single TestOpened event in {r['transactionHash']}")
            t = ch.test(ids[0], block=int(r["blockNumber"], 16))
            att.update(id=ids[0], openTx=r["transactionHash"], openBlock=t["openBlock"])
            store.save(st)
            if os.environ.get("TENNY_TEST_CRASH") == f"after-open:{bits}":
                raise SystemExit("test crash after open")
        tid, target = att["id"], att["openBlock"] + 4
        sname = f"seal-{day}-{bits}-{att['n']}"
        if not st.get("sends", {}).get(sname, {}).get("raw"):
            t0 = time.time()
            while rpc.head() <= target or ch.arb_block() <= target:
                if time.time() - t0 > 120:
                    raise Stop(f"the chain did not pass block {target} in 2 minutes")
                time.sleep(0.2)
            if ch.test(tid)["sealSeq"]:
                att.update(status="sealed-by-other")
                slot["sealedId"] = tid
                store.save(st)
                say(f"{bits} bits: test {tid} was sealed by someone else")
                return slot
            late = ch.arb_block() - target
            if late > cfg["sealMarginBlocks"]:
                att["status"] = "missed"
                store.save(st)
                say(f"{bits} bits: test {tid} is {late} blocks past its seed block; left to expire")
                continue
            bh = ch.arb_hash(target)
            node = rpc.block(target)["hash"]
            if "0x" + bh.hex() != node.lower():
                raise Stop(f"ArbSys gives {bh.hex()} for block {target}, the node gives {node}")
            curve, x, y, ykept = seal_point(cfg["primes"], cfg["ladder"], tid, bits, bh)
            data = calldata("sealTest(uint256,uint256)", tid, y)
            for _ in range(6):  # a node a block behind can answer TooSoon for a moment
                err = sender.simulate(cfg["ladder"], data)
                if not err or EXPIRED[2:] in err:
                    break
                time.sleep(0.5)
            if err and EXPIRED[2:] in err:
                att["status"] = "missed"
                store.save(st)
                say(f"{bits} bits: test {tid} expired before the seal; left to expire")
                continue
            if err:
                raise Stop(f"sealTest({tid}) would revert: {err}")
            att.update(curve=curve, qx=str(x), qy=str(ykept), sealData=data)
            store.save(st)
        r = sender.send(sname, cfg["ladder"], att["sealData"])
        st, slot, att = reload()
        if r is None:
            att["status"] = "reverted"
            store.save(st)
            continue
        t = ch.test(tid, block=int(r["blockNumber"], 16))
        if not t["sealSeq"] or str(t["qx"]) != att["qx"] or str(t["qy"]) != att["qy"] or t["curve"] != att["curve"]:
            raise Stop(f"test {tid}: the sealed point differs from the one computed from block {target}")
        att.update(status="sealed", sealTx=r["transactionHash"])
        slot["sealedId"] = tid
        store.save(st)
        say(f"{bits} bits: test {tid} sealed on curve {t['curve']}")
        return slot


def daily(cfg, rpc, store, sender, report=True):
    day = os.environ.get("TENNY_DAY") or utc_day()  # TENNY_DAY: fork tests only
    errors = []
    for bits in cfg["speedTestBits"]:
        try:
            open_and_seal(cfg, rpc, store, sender, bits, day)
        except Stop as e:
            errors.append(f"{bits}-bit speed test: {mask(e)}")
            say(f"{bits} bits: STOPPED: {e}")
    d = os.path.join(store.root, "reports", day)
    os.makedirs(d, exist_ok=True)
    try:
        update_events(cfg, rpc, store)
        f = facts(cfg, rpc, store, sender, day)
    except Stop as e:
        errors.append(f"reading the chain: {mask(e)}")
        with open(os.path.join(d, "report.txt"), "w") as fh:
            fh.write(f"Tenny daily report, {day} (UTC)\n\nNo report: " + "; ".join(errors) + "\n")
        raise Stop("; ".join(errors))
    f["errors"] = errors
    ftxt = facts_text(f)
    with open(os.path.join(d, "facts.json"), "w") as fh:
        json.dump(f, fh, indent=1, sort_keys=True)
    rep = {"skipped": "report off"}
    if report:
        try:
            rep = write_report(cfg, store, f, ftxt, os.environ.get("TENNY_REPORT_LABEL", ""))
        except Stop as e:
            rep = {"skipped": mask(e)}
    with open(os.path.join(d, "model.json"), "w") as fh:
        json.dump(rep, fh, indent=1, sort_keys=True)
    summary = rep.get("text") or f"(no summary today: {rep.get('skipped') or 'the model text was refused twice'})"
    exp = exposure_text(cfg, day)
    parts = [f"Tenny daily report, {day} (UTC)", "", summary, "", ftxt, ""] + ([exp, ""] if exp else []) + ["On chain:"]
    parts += links(cfg, f) or ["nothing sent today"]
    if f["warnings"] or errors:
        parts += ["", "Warnings:"] + f["warnings"] + errors
    with open(os.path.join(d, "report.txt"), "w") as fh:
        fh.write("\n".join(parts) + "\n")
    say("\n".join(parts))
    if errors:
        raise Stop("; ".join(errors))
    return f, rep


# ---------------------------------------------------------------- check

def check(cfg, rpc, sender):
    cid = int(rpc.req("eth_chainId", []), 16)
    if cid != cfg["chainId"]:
        raise Stop(f"the RPC answers as chain {cid}, not {cfg['chainId']}")
    for a in ("ladder", "guard", "gate", "lease", "vault", "creatorFeeSplitter"):
        if len(rpc.req("eth_getCode", [cfg[a], "latest"])) <= 4:
            raise Stop(f"no code at {a} {cfg[a]}")
    ch = Chain(cfg, rpc)
    if addr(ch.u(cfg["guard"], "LADDER()")[0]) != cfg["ladder"].lower():
        raise Stop("the guard does not read this ladder")
    for k, want in (("VAULT()", cfg["vault"]), ("OPERATOR()", cfg["operator"]), ("GATE()", cfg["gate"])):
        if addr(ch.u(cfg["lease"], k)[0]) != want.lower():
            raise Stop(f"lease {k} is not {want}")
    if sender.keystore_address() != cfg["operator"].lower():
        raise Stop("the keystore does not open to the operator")
    head = rpc.head()
    n = len(rpc.logs(cfg["guard"], [], head - 200_000, head))
    say(f"chain {cid}, head {head}, contracts and lease wiring checked, keystore opens to the operator; "
        f"eth_getLogs over 200000 blocks answered ({n} logs, span {rpc.span})")
    if cfg.get("raetoKeyFile"):
        me = Raeto(cfg, sender.s).me()
        if cfg["vault"].lower() not in json.dumps(me).lower():
            raise Stop("/v1/me does not name Tenny's vault")
        bal = me.get("balance_usd", (me.get("account") or {}).get("balance_usd"))
        say(f"Raeto account of the vault answers; balance_usd {bal}")
        spent = Raeto(cfg, sender.s).spent_today()  # both ledgers, the API's included, must be readable
        say(f"Raeto spending today, reports and Ask together: {spent:.6f} of {cfg['raetoDailyUsd']} USD")


def main():
    if len(sys.argv) != 2 or sys.argv[1] not in ("check", "watch", "daily", "status"):
        sys.exit(__doc__)
    cfg = load_config()
    store = Store(cfg["stateDir"])
    if sys.argv[1] == "status":
        rd = os.path.join(store.root, "reports")
        days = sorted(os.listdir(rd)) if os.path.isdir(rd) else []
        print(open(os.path.join(rd, days[-1], "report.txt")).read() if days else "no report yet")
        return
    try:
        url = rpc_url(cfg)
        SECRETS.extend([url, url.rsplit("/", 1)[-1], private_file(cfg["passwordFile"])])
        rpc = Rpc(url)
        sender = Sender(cfg, rpc, store, url)
        if sys.argv[1] == "check":
            check(cfg, rpc, sender)
            return
        lk = lock(store, 0 if sys.argv[1] == "watch" else cfg["dailyLockWaitSeconds"])
        if lk is None:
            if sys.argv[1] == "watch":
                say("the daily run holds the lock; this minute skipped")
                return
            raise Stop("another run held the lock for too long; the daily run did not start")
        cid = int(rpc.req("eth_chainId", []), 16)
        if cid != cfg["chainId"]:
            raise Stop(f"the RPC answers as chain {cid}, not {cfg['chainId']}")
        if sys.argv[1] == "watch":
            watch(cfg, rpc, store, sender)
        else:
            daily(cfg, rpc, store, sender, report=os.environ.get("TENNY_REPORT") != "0")
    except Stop as e:
        say(f"STOPPED: {e}")
        sys.exit(1)


if __name__ == "__main__":
    main()
