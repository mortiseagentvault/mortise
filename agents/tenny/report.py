"""The daily report: facts read from the chain, a summary line from the model checked word by word against them, and
the exposure map's totals."""
import datetime
import json
import os
import re

from abi import topic, words
from chain import Chain
from common import DAY, eth, mask, utc_day
from raeto import Raeto

def facts(cfg, rpc, store, sender, day):
    ch = Chain(cfg, rpc)
    latest = rpc.block("latest")
    head, t_now = int(latest["number"], 16), int(latest["timestamp"], 16)  # chain time, not this server's clock
    since = ch.block_at(t_now - DAY)
    f = {"day": day, "readAt": t_now, "headBlock": head, "fromBlock": since}
    f["bellwether"] = ch.bellwether()
    st = store.load()
    tests = []
    for bits in (144, 160, 176):
        slot = st.get("days", {}).get(day, {}).get(str(bits), {})
        for a in slot.get("attempts", []):
            tests.append({"bits": bits, "id": a.get("id"), "status": a.get("status", "open"),
                          "openTx": a.get("openTx"), "sealTx": a.get("sealTx")})
    f["testsToday"] = tests
    closed = []
    count = f["bellwether"]["speedTestCount"]
    for i in range(max(1, count - 40), count + 1):
        t = ch.test(i)
        end = t["openedAt"] + DAY
        if t_now - DAY <= end < t_now:
            closed.append({"id": i, "bits": t["bits"], "sealed": bool(t["sealSeq"]),
                           "answered": int(t["solver"], 16) != 0})
    f["answerWindowsClosed"] = closed
    dist = rpc.logs(cfg["creatorFeeSplitter"], [topic("Distributed(uint256,uint256,uint256)")], since,
                    head - cfg["confirmBlocks"])
    f["distribute"] = [{"tx": lg["transactionHash"], "claimedWei": words(lg["data"])[0],
                        "toPotWei": words(lg["data"])[1]} for lg in dist]
    f["optedInVaults"] = sum(1 for v in st.get("levels", {}).values() if v)
    f["triggersToday"] = [e for e in store.lines("events.jsonl") if e.get("event") == "TriggerSent"
                          and e.get("ok") and e["block"] >= since]
    lease = cfg["lease"]
    until = ch.u(lease, "leaseUntil()")[0]
    f["lease"] = {"until": until, "live": bool(ch.u(lease, "isLive()")[0]),
                  "daysLeft": round(max(0, until - t_now) / DAY, 1)}
    f["vaultPaused"] = bool(ch.u(cfg["gate"], "isPaused(address)", cfg["vault"])[0])
    f["operator"] = {"balanceWei": rpc.balance(cfg["operator"]), "spentTodayWei": sender.spent_today()}
    f["rungsToday"] = [r for r in store.lines("gpu.jsonl") if r.get("day") == day]
    warnings = []
    if not f["lease"]["live"]:
        warnings.append("Tenny's lease is not live (ended or expired): the agent paths of the vault are closed")
    elif f["lease"]["daysLeft"] < cfg["leaseWarnDays"]:
        warnings.append(f"lease ends in {f['lease']['daysLeft']} days: renew it from the app")
    if f["operator"]["balanceWei"] < cfg["operatorMinWei"]:
        warnings.append(f"operator holds {eth(f['operator']['balanceWei'])} ETH: top it up")
    if f["vaultPaused"]:
        warnings.append("Tenny's vault is paused: Raeto use stopped until the root lifts the pause")
    f["warnings"] = warnings
    return f


def facts_text(f):
    b = f["bellwether"]
    sealed = [t for t in f["testsToday"] if t["status"] == "sealed"]
    others = [t for t in f["testsToday"] if t["status"] == "sealed-by-other"]
    lines = [
        f"Date (UTC): {f['day']}",
        f"Bellwether signal: {b['signal']} (0 means no alert)",
        f"Largest fallen rung: {b['highestFallenBits']} bits; fallen rungs: {len(b['fallenRungs'])}",
        f"Research pot: {eth(b['potWei'])} ETH",
        f"Speed tests opened since launch: {b['speedTestCount']}",
        f"Speed tests sealed today by Tenny: {len(sealed)} ({', '.join(str(t['bits']) for t in sealed) or 'none'} bits)",
        f"Speed tests missed today (seal window passed): {sum(1 for t in f['testsToday'] if t['status'] == 'missed')}",
    ]
    if others:
        lines.append(f"Tests Tenny opened that another sender sealed first: {len(others)}")
    closed = f["answerWindowsClosed"]
    lines.append(f"Speed tests whose 24-hour answer window closed: {len(closed)}; answered: "
                 f"{sum(1 for t in closed if t['answered'])}")
    if b["fastestSeconds"]:
        lines.append("Fastest answered test: " + ", ".join(f"{k} bits in {v} seconds" for k, v in
                                                           sorted(b["fastestSeconds"].items())))
    else:
        lines.append("Speed tests ever answered: none")
    claimed = sum(d["claimedWei"] for d in f["distribute"])
    topot = sum(d["toPotWei"] for d in f["distribute"])
    lines.append(f"Creator fees claimed by distribute() in the last 24 hours: {eth(claimed)} ETH, of which "
                 f"{eth(topot)} ETH to the research pot")
    lines.append(f"Vaults opted in to Bellwether: {f['optedInVaults']}; pauses sent today: {len(f['triggersToday'])}")
    lines.append(f"Tenny's lease: {'live' if f['lease']['live'] else 'not live'}, {f['lease']['daysLeft']} days left")
    for r in f.get("rungsToday", []):
        where = f"a rented {r['gpu']}" if r.get("gpu") else "this server"
        cost = f", {r['usdg'] / 10**6:.4f} USDG paid" if r.get("usdg") else ""
        lines.append(f"Rung Tenny solved today: rung {r['rung']}, {r['bits']} bits, answer found in "
                     f"{r['seconds']} seconds on {where}{cost}")
    lines.append(f"Tenny's vault paused: {'yes' if f['vaultPaused'] else 'no'}")
    return "\n".join(lines)


# The model writes words only. Every number in the report comes from the facts block the server prints beside it, so
# the model's text may hold no digits, no number words and nothing about the future, advice, prices or people.
BANNED = re.compile(
    r"\b(i|me|my|we|our|us|will|would|could|should|shall|might|may|likely|unlikely|expect\w*|predict\w*|forecast\w*|"
    r"soon|next|future|tomorrow|going to|near|close to|approach\w*|buy|sell|price\w*|invest\w*|profit\w*|moon|pump|"
    r"dump|recommend\w*|advise\w*|advice|guarantee\w*|safe|safer|unsafe|risk\w*|"
    r"zero|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|"
    r"seventeen|eighteen|nineteen|twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety|hundred\w*|thousand\w*|"
    r"million\w*|billion\w*|trillion\w*|dozen\w*|half|double|triple|twice|thrice|"
    r"first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth)\b", re.IGNORECASE)


TREND = re.compile(r"\b(gr[eo]w\w*|rose|ris\w*|fell|fall\w*|increas\w*|decreas\w*|accelerat\w*|progress\w*|"
                   r"trend\w*|sharp\w*|surg\w*|drop\w*|spik\w*|climb\w*|jump\w*|declin\w*|threat\w*|break\w*|"
                   r"broke\w*|crack\w*|danger\w*|alarming|worr\w*)\b", re.IGNORECASE)
NEGATED = r"\b(no|not|never|without|none of the|none)\s+(\w+\s+){0,3}"


def _claims(text, word):
    """Whether text uses `word` (a regex) other than right after a negation."""
    plain = re.sub(NEGATED + word, " ", text, flags=re.IGNORECASE)
    return re.search(r"\b" + word, plain, re.IGNORECASE) is not None


def check_text(text, f=None):
    """Reasons the model's text is refused: anything that is not plain words, and, with the facts, any claim they do
    not support."""
    bad = []
    if re.search(r"\d", text):
        bad.append("digits (numbers are printed by the server)")
    m = sorted({x.lower() for x in BANNED.findall(text)} | {x.lower() for x in TREND.findall(text)})
    if m:
        bad.append("words not allowed: " + ", ".join(m))
    if re.search(r"https?:|www\.|@|\$|0x", text, re.IGNORECASE):
        bad.append("links, handles, currency signs or hex")
    if not 40 <= len(text) <= 700:
        bad.append(f"length {len(text)}")
    if f is not None:
        statuses = [t["status"] for t in f["testsToday"]]
        if f["bellwether"]["signal"] == 0 and _claims(text, r"alert"):
            bad.append("an alert, while the signal is 0")
        if not f["vaultPaused"] and not f["triggersToday"] and _claims(text, r"paus"):
            bad.append("a pause, while nothing was paused")
        lease_live = (f.get("lease") or {}).get("live", True)
        words = ["miss", "skipp"] + (["expir"] if lease_live else []) + ([] if f.get("errors") else ["fail"])
        if "missed" not in statuses and _claims(text, "(" + "|".join(words) + ")"):
            bad.append("a missed or failed test, while none was")
        if "sealed" not in statuses and _claims(text, r"seal"):
            bad.append("a sealed test, while Tenny sealed none")
        if not f["warnings"] and not f.get("errors") and _claims(text, r"(warn|error|problem|issue)"):
            bad.append("a warning, while there is none")
        denies = lambda word: re.search(NEGATED + word, text, re.IGNORECASE) is not None  # noqa: E731
        if f["bellwether"]["signal"] > 0 and denies(r"alert"):
            bad.append("no alert, while the signal is above 0")
        if (f["vaultPaused"] or f["triggersToday"]) and denies(r"paus"):
            bad.append("no pause, while a vault was paused")
        # "no seal window passed without a seal" affirms the seals, and only when every test was sealed.
        t = text
        if statuses and all(x == "sealed" for x in statuses):
            t = re.sub(r"\bno\s+seal\s+windows?\s+(\w+\s+){0,3}without\s+(\w+\s+){0,2}seal\w*", " ", t,
                       flags=re.IGNORECASE)
        if "sealed" in statuses and (re.search(NEGATED + r"seal", t, re.IGNORECASE)
                                     or re.search(r"\bsealed\s+nothing\b|\bunseal", t, re.IGNORECASE)):
            bad.append("no seal, while Tenny sealed tests")
    return bad


SYSTEM = ("You write the summary line of the daily work log of Tenny, the agent of Mortise, a post-quantum vault for "
          "AI agents on Robinhood Chain. The server prints every number below your text, so write no digits and no "
          "number words at all. Write two to four plain English sentences that say in words what the facts show "
          "about the day: whether Tenny's speed tests were sealed, whether the Bellwether signal shows an alert, "
          "and any warning. Write about nothing else: no sentence about the research pot, creator fees, balances, "
          "amounts or the lease unless a warning names it, and no word for any change, such as grew, rose, fell or "
          "increased. For a warning, say what it is as it stands now, for example that the lease has only a few days "
          "left and needs renewing from the app. "
          "Describe only what happened and what the chain shows now: nothing about the future, no "
          "advice, no prices, no opinion about anyone. Refer to Tenny in the third person; never write I, we, our "
          "or us. No markdown, no links.")


def write_report(cfg, store, f, ftxt, label=""):
    out = {"text": None, "model": None, "attempts": [], "costUsd": [], "refused": []}
    if f["vaultPaused"]:
        out["skipped"] = "vault paused"
        return out
    raeto = Raeto(cfg, store)
    warns = "; ".join(f["warnings"] + f.get("errors", [])) or "none"
    msgs = [{"role": "system", "content": SYSTEM}, {"role": "user", "content": label + ftxt + "\nWarnings: " + warns}]
    for _ in range(2):
        text, cost, model, asked = raeto.chat(msgs, "daily report")
        out["costUsd"].append(cost)
        out["model"] = model
        out["attempts"].append({"asked": asked, "served": model, "fallback": asked != cfg["raetoModel"]})
        bad = check_text(text, f)
        if not bad:
            out["text"] = text
            return out
        out["refused"].append({"text": text, "reasons": bad})
        msgs += [{"role": "assistant", "content": text},
                 {"role": "user", "content": "Rewrite it. Problems: " + "; ".join(bad) + ". Remove the words or claims "
                  "named; delete a sentence only if its topic is not allowed. Keep at least two sentences and add no "
                  "new topic."}]
    return out


def links(cfg, f):
    x = cfg["explorer"].rstrip("/") + "/tx/"
    out = []
    for t in f["testsToday"]:
        if t.get("openTx"):
            out.append(f"{t['bits']}-bit test {t['id']} opened: {x}{t['openTx']}")
        if t.get("sealTx"):
            out.append(f"{t['bits']}-bit test {t['id']} sealed: {x}{t['sealTx']}")
    for d in f["distribute"]:
        out.append(f"distribute() claimed {eth(d['claimedWei'])} ETH: {x}{d['tx']}")
    for e in f["triggersToday"]:
        out.append(f"pause sent for vault {e['vault']}: {x}{e['tx']}")
    return out


def exposure_summary(m):
    """Plain lines for the daily report. Aggregates only."""
    def line(right, label):
        r = m["rights"][right]
        total = sum(r.values())
        s = (f"{label}: {total}; exposed keys alone: {r['exposed']}; ECDSA keys alone, not all exposed: {r['key']}; "
             f"Mortise post-quantum vault: {r['pq']}; other contracts: {r['other']}")
        p = (m.get("previous") or {}).get("rights", {}).get(right)
        if p:
            d = r["exposed"] - p["exposed"]
            s += f" (exposed {'+' if d >= 0 else ''}{d} since {m['previous']['day']})"
        return s
    return "\n".join([
        f"Quantum exposure map of Robinhood Chain at block {m['block']} (lower bound: a key counts as exposed once "
        "it has sent a transaction here)",
        line("owner", "Contract ownership rights (ProxyAdmins and beacons included)"),
        line("upgrade", "Proxy upgrade rights (beacon proxies counted one by one)"),
        f"Safes holding a right directly: {m['safes']['holding']}; every signer an ECDSA key: "
        f"{m['safes']['allSignersEcdsa']}; threshold met by exposed keys: {m['safes']['exposedKeysMeetThreshold']}",
        f"Timelocks holding a right directly: {m['timelocks']['holding']}; with a path through exposed keys: "
        f"{m['timelocks']['exposedPath']}",
    ])


def exposure_text(cfg, day):
    """The exposure map lines for a report: the newest map from this day or the two before it, else nothing. A map
    that cannot be read is named in the report and never stops it."""
    try:
        root = os.path.join(cfg["stateDir"], "exposure")
        if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", day) or not os.path.isdir(root):
            return ""
        t0 = datetime.datetime.strptime(day, "%Y-%m-%d").replace(tzinfo=datetime.timezone.utc).timestamp()
        lo = utc_day(t0 - 2 * DAY)
        days = sorted(x[:-5] for x in os.listdir(root) if re.fullmatch(r"\d{4}-\d{2}-\d{2}\.json", x))
        days = [d for d in days if lo <= d <= day]
        if not days:
            return ""
        with open(os.path.join(root, days[-1] + ".json")) as f:
            return exposure_summary(json.load(f))
    except Exception as e:  # noqa: BLE001 - the report goes out whatever is in this file
        return f"Quantum exposure map: unreadable ({mask(e)})"
