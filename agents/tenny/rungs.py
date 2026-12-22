#!/usr/bin/env python3
"""Tenny's rung job: solve one Bellwether ladder rung a day and record the answer on chain.

  rungs.py next     print the next unfallen rung in reach and how it would be solved
  rungs.py solve    solve today's rung, commit, reveal, and write what it cost
  rungs.py refund   send what the payer key still holds back to the vault

Small rungs are solved on this server in a second or two. From 64 bits the walk goes to a GPU rented from Texel
and paid by x402 from Tenny's own vault: the vault funds a one-time payer key with exactly the price and the key
signs the payment. Rungs below 144 bits pay no reward and never raise the Bellwether signal, so this job records
a measurement and moves nothing else. The answer is checked against the curve here and simulated against the
ladder before the reveal is sent, and every payment is written down as soon as it is made, whether or not the
run goes on to finish.
"""
import fcntl
import hashlib
import json
import os
import re
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)  # python3 -I leaves the script's folder out

from abi import calldata  # noqa: E402
from chain import Chain, Rpc, retry  # noqa: E402
from common import (SECRETS, Stop, Store, load_config, lock, mask, now, private_file, rpc_url, say,  # noqa: E402
                    utc_day)
from sender import Sender  # noqa: E402
import x402pay  # noqa: E402
from texel import Remote, Texel  # noqa: E402


def unlock(lk):
    """Lets the watch and daily runs through while this job waits on a rented machine: they share one lock and
    the wait sends nothing to the chain."""
    if lk is not None:
        fcntl.flock(lk, fcntl.LOCK_UN)


def relock(lk, wait):
    """Takes the lock back before sending anything again. False when another run still holds it."""
    if lk is None:
        return True
    deadline = time.time() + wait
    while True:
        try:
            fcntl.flock(lk, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return True
        except BlockingIOError:
            if time.time() >= deadline:
                return False
            time.sleep(1)


# ---------------------------------------------------------------- choosing the rung

def rung_bits(i):
    if i < 4:
        return [6, 8, 12, 16][i]
    if i < 6:
        return 8 * (i - 1)
    return 16 * (i - 3)


def next_rung(cfg, chain):
    """The smallest unfallen rung this job may take: below the ladder's reward line and within reach."""
    for i in range(cfg["rungCount"]):
        bits = rung_bits(i)
        if bits > cfg["rungMaxBits"]:
            return None
        if not chain.rung(i)["k"]:
            return i, bits
    return None


def pick_rung(cfg, chain):
    """Today's rung: the smallest unfallen one, or the one TENNY_RUNG names for a run by hand. A named rung must
    still be unfallen and within reach, so a run by hand can never commit to a rung the ladder already holds."""
    want = os.environ.get("TENNY_RUNG")
    if not want:
        return next_rung(cfg, chain)
    try:
        index = int(want)
    except ValueError:
        raise Stop(f"TENNY_RUNG is {want!r}, which is not a rung number")
    if not 0 <= index < cfg["rungCount"]:
        raise Stop(f"rung {index} is not on this ladder")
    bits = rung_bits(index)
    if bits > cfg["rungMaxBits"]:
        raise Stop(f"rung {index} is {bits} bits, past the {cfg['rungMaxBits']} bits this job takes")
    if chain.rung(index)["k"]:
        raise Stop(f"rung {index} has already fallen")
    say(f"TENNY_RUNG names rung {index}")
    return index, bits


def walk_plan(cfg, bits):
    """The walk size for a rung, from the plans in the config."""
    for plan in cfg["rungPlans"]:
        if bits <= plan["bits"]:
            return plan
    raise Stop(f"no walk plan for {bits} bits")


# ---------------------------------------------------------------- solving

def solve_here(cfg, index, plan, work):
    """Solves the rung on this server with the C program, for rungs small enough not to load it."""
    params = {"program": [os.path.join(HERE, "ecbench_cpu"), "cpu"], "walkers": plan["walkers"],
              "steps": plan["steps"], "dpBits": plan["dpBits"], "tries": plan.get("tries", 6), "work": work}
    path = os.path.join(work, "plan.json")
    json.dump(params, open(path, "w"))
    out = os.path.join(work, "k.json")
    try:
        r = subprocess.run([sys.executable, "-I", os.path.join(HERE, "solve_rung.py"), str(index), path,
                            "--out", out], capture_output=True, text=True, timeout=plan.get("timeout", 1800))
    except subprocess.TimeoutExpired:
        raise Stop(f"the local walk for rung {index} ran past {plan.get('timeout', 1800)} seconds")
    say(mask(r.stdout.strip()[-800:]))
    if r.returncode != 0 or not os.path.exists(out):
        raise Stop(f"the local walk did not solve rung {index}: {mask(r.stderr.strip()[-300:])}")
    return json.load(open(out)), {"where": "server", "program": "ecbench_cpu"}


GPU_PROGRAM = os.path.join(HERE, "ecbench_gpu")


def remote_setup(digest):
    """What the rented machine runs before the walk. The walk program comes built from this server (build_gpu.sh),
    so the machine needs only the NVIDIA driver and python3. What the machine is gets printed before any check,
    so a failure carries its own evidence."""
    return (
        "cd ~/tenny; "
        'echo "os: $(uname -srm)"; '
        'echo "glibc: $(ldd --version 2>&1 | head -1)"; '
        'echo "python3: $(command -v python3 || echo none)"; '
        "nvidia-smi --query-gpu=name,driver_version,memory.total --format=csv,noheader 2>&1 || echo NO_NVIDIA_SMI; "
        "python3 -c 'import sys; sys.exit(sys.version_info < (3, 8))' || { echo NO_PYTHON38; exit 91; }; "
        f"echo '{digest}  ecbench_gpu' | sha256sum -c --quiet || {{ echo BAD_PROGRAM; exit 92; }}; "
        "mv -f ecbench_gpu ecbench && chmod 700 ecbench || exit 93; "
        "rc=0; ./ecbench >start.txt 2>&1 || rc=$?; "
        "[ $rc = 1 ] || { cat start.txt; echo PROGRAM_DOES_NOT_START; exit 94; }; "
        "echo program: starts"
    )


def measure_rate(r, index, plan, log, seconds=240):
    """Point additions a second on the rented GPU, from a walk of a few launches at the plan's own size. Returns None
    when the machine prints no rate; the walk then goes ahead on the plan as written."""
    spl = int(plan.get("stepsPerLaunch", 1024))
    probe = {"program": ["./ecbench", "gpudp"], "walkers": plan["walkers"], "steps": 3 * spl, "dpBits": plan["dpBits"],
             "stepsPerLaunch": spl, "tries": 1, "work": "probe"}
    code, out, err = r.run(
        "cd ~/tenny && mkdir -p probe && cat > probe.json <<'JSON'\n" + json.dumps(probe) + "\nJSON\n"
        f"timeout {seconds} python3 -I solve_rung.py {index} probe.json", timeout=seconds + 60)
    log.append({"at": now(), "what": "rate", "value": {"code": code, "out": mask(out[-1500:]),
                                                       "err": mask(err[-1500:])}})
    m = re.search(r"RATE ([0-9.eE+]+) adds/s", out)
    if not m or not float(m.group(1)):
        say(f"  the machine printed no rate ({code}): {mask((out + err)[-300:])}")
        return None
    return float(m.group(1))


def curve_limbs(index):
    """The 64-bit limbs the rung's prime takes. A curve of two limbs walks at about half the rate of one of a single
    limb, so a rate measured on one is no estimate for the other."""
    from solve_rung import load_rung
    return load_rung(index)[0].N


def last_rate(cfg, store, limbs, walkers):
    """The rate this job measured on the same card, at the same curve size and the same number of walkers, for a run
    whose probe says nothing. A rate from another size is not used: it would be an estimate, not a measurement."""
    for rec in reversed(store.lines("gpu.jsonl")):
        if (rec.get("gpu") == cfg["texelGpu"] and rec.get("addsPerSecond") and rec.get("limbs") == limbs
                and rec.get("walkers") == walkers):
            return float(rec["addsPerSecond"]), rec.get("day")
    return None, None


def fit_walk(cfg, plan, rate, have):
    """The walk that fits `have` seconds at `rate`: its steps (the plan's own size at most, whole launches), how many
    walks fit, and the seconds one of them takes. A walk costs GPU time for its additions and then CPU time on the
    rented machine to read the distinguished points back and replay two of them, which is what `rungReplaySeconds`
    per million steps and `rungRecoverSeconds` stand for."""
    spl = int(plan.get("stepsPerLaunch", 1024))
    gpu = plan["walkers"] / (rate * cfg["rungRateSafety"])  # seconds of GPU per step
    cpu = cfg["rungReplaySeconds"] / 1e6                    # seconds of answer recovery per step
    base = cfg["rungRecoverSeconds"]
    steps = int(max(0, have - base) / (gpu + cpu))
    steps = int(plan["steps"]) if steps >= int(plan["steps"]) else max(spl, steps // spl * spl)
    seconds = steps * (gpu + cpu) + base
    tries = max(1, min(int(plan.get("tries", 1)), int(have // seconds) if seconds else 1))
    return steps, tries, seconds


def buy_minutes(cfg, plan, rate, have, instance_id, texel, store, log):
    """Minutes bought so the plan's own walk fits, within this job's limits. A seller that refuses or a payment that
    cannot be made costs the rental nothing: the walk is shortened instead."""
    full = fit_walk(cfg, plan, rate, 10 ** 9)[2]
    want = int((full - have) / 60) + 1
    price = want * cfg["usdgPerGpuMinute"]
    spent = spent_today(store)
    # Minutes that still leave the walk too short are money for nothing: either the whole gap is bought, or none of it.
    if want < 1 or want > cfg["rungExtraMinutesMax"] or price > cfg["x402MaxPaymentUsdg"] \
            or spent + price > cfg["gpuDailyUsdg"]:
        say(f"  the {want} more minutes this walk needs would cost about {price} USDG raw units, over this job's "
            f"limits ({cfg['rungExtraMinutesMax']} minutes at a time, {spent} of {cfg['gpuDailyUsdg']} spent today)")
        return 0, 0, None
    try:
        paid = texel.add_minutes(instance_id, want, max_value=price + cfg["usdgPerGpuMinute"])
    except Stop as e:
        log.append({"at": now(), "what": "minutes-refused", "value": {"minutes": want, "why": mask(str(e))[:300]}})
        say(f"  more minutes could not be bought: {mask(e)}")
        return 0, 0, None
    log.append({"at": now(), "what": "minutes", "value": {"minutes": want, "usdg": paid["payment"]["value"],
                                                          "fundingTx": paid["fundingTx"]}})
    say(f"  bought {want} more minutes for {paid['payment']['value']} USDG raw units, tx {paid['fundingTx']}")
    return want, int(paid["payment"]["value"]), paid["fundingTx"]


def end_rental(texel, instance_id, store):
    """Ends a rental and checks it really ended. Never raises: an answer already paid for is not lost to this."""
    ended, note = False, ""
    for attempt in (1, 2):
        try:
            status, text = texel.terminate(instance_id)
            if status in (200, 202, 204, 404):
                ended = True
                note = f"terminate answered {status}"
                break
            note = f"terminate answered {status}: {text[:120]}"
        except Exception as e:  # noqa: BLE001
            note = f"terminate failed: {mask(str(e))[:160]}"
        if attempt == 1:
            time.sleep(5)
    if ended:
        try:
            left = texel.get(instance_id)
            state = str(left.get("status") or left.get("state") or "")
            if left.get("ssh") and state.lower() in ("running", "active", ""):
                ended = False
                note = f"Texel still describes the instance as {state or 'running'}"
        except Exception:  # noqa: BLE001
            pass  # a 404 or an unreadable answer after a 2xx terminate is not evidence the machine is still up
    try:
        st = store.load()
        rentals = [r for r in st.get("rentals", []) if r.get("id") != instance_id]
        if not ended:
            rentals.append({"id": instance_id, "at": now(), "note": note, "endedCleanly": False})
        st["rentals"] = rentals
        store.save(st)
    except Exception as e:  # noqa: BLE001  the rental's fate must not replace the run's own error
        say(f"  the rental record could not be written: {mask(str(e))[:160]}")
    say(f"  rental {'ended' if ended else 'MAY STILL BE RUNNING'}: {note}")
    return ended


def solve_on_gpu(cfg, index, bits, plan, work, payer, store, log, keep, lk=None):
    """Rents a GPU from Texel, walks there, and brings the answer back. The answer is handed to `keep` the
    moment it is read, before the rental is ended, because it was paid for. Always ends the rental and always
    writes the session's log."""
    if not os.path.isfile(GPU_PROGRAM):
        raise Stop(f"{GPU_PROGRAM} is missing; nothing was paid")
    digest = hashlib.sha256(open(GPU_PROGRAM, "rb").read()).hexdigest()
    limbs = curve_limbs(index)
    texel = Texel(cfg, payer, log)
    public_key = Remote.make_key(work)
    minutes = int(plan.get("minutes", cfg["rungBlockMinutes"]))
    started = time.time()
    paid_usdg, extra_txs = 0, []
    inst, paid = texel.rent(minutes, public_key)
    instance_id = inst["id"]
    st = store.load()
    st["rentals"] = [r for r in st.get("rentals", []) if r.get("id") != instance_id] + \
        [{"id": instance_id, "at": now(), "minutes": minutes, "rung": index}]
    store.save(st)
    paid_usdg = int(paid["payment"]["value"])
    say(f"  rented {cfg['texelGpu']} for {minutes} minutes, instance {instance_id}, {paid_usdg} USDG raw")
    # The rest of the rental sends nothing to the chain, so the watch job gets its minute back meanwhile.
    unlock(lk)
    try:
        def left(margin):
            return int(minutes * 60 - (time.time() - started) - margin)

        if left(120) < 60:
            raise Stop("the rental has too little time left to start the walk")
        (host, port, user), full = texel.wait_ssh(instance_id, min(cfg["texelReadySeconds"], max(30, left(180))))
        r = Remote(work, host, port, user)
        r.wait(min(cfg["sshWaitSeconds"], max(30, left(150))))
        code, out, err = r.run("mkdir -p ~/tenny", timeout=120)
        if code != 0:
            raise Stop(f"the rented machine refused a first command: {mask(err[:300])}")
        r.put([GPU_PROGRAM, os.path.join(HERE, "solve_rung.py"),
               os.path.join(HERE, "rung_curves.json")], "~/tenny/")
        build_seconds = min(cfg["buildSeconds"], max(60, left(120)))
        code, out, err = r.run(remote_setup(digest), timeout=build_seconds)
        log.append({"at": now(), "what": "build", "value": {"code": code, "out": mask(out[-1500:]),
                                                            "err": mask(err[-1500:])}})
        if code != 0:
            raise Stop(f"the rented machine is not ready to walk ({code}): {mask((out + err)[-600:])}")
        say("  " + " | ".join(l for l in out.splitlines() if l.strip())[:300])
        # What the card really does, before the walk: the plan's own numbers are only an estimate of its speed.
        rate = measure_rate(r, index, plan, log, min(240, max(60, left(150))))
        if not rate:
            rate, day = last_rate(cfg, store, limbs, int(plan["walkers"]))
            if rate:
                say(f"  the rate measured on {day} at this curve size is used instead: {rate / 1e9:.2f} billion "
                    f"additions a second")
            else:
                rate = float(cfg["rungUnknownRate"])
                say(f"  no rate was ever measured at this curve size, so the walk is sized for "
                    f"{rate / 1e9:.2f} billion additions a second, well below what the card should do")
        steps, tries, seconds = fit_walk(cfg, plan, rate, left(90))
        say(f"  the plan's walk of {plan['steps']} steps needs {fit_walk(cfg, plan, rate, 10 ** 9)[2]:.0f} s at that "
            f"rate, {left(90)} s are paid for")
        if steps < int(plan["steps"]):
            # The purchase sends a transaction, so this run holds the lock again while it does.
            held = relock(lk, cfg["rungLockWaitSeconds"])
            more, more_usdg, tx = buy_minutes(cfg, plan, rate, left(90), instance_id, texel, store, log)
            if held:
                unlock(lk)
            if more:
                minutes += more
                paid_usdg += more_usdg
                extra_txs.append(tx)
                log.append({"at": now(), "what": "instance", "value": mask(json.dumps(texel.get(instance_id))[:800])})
            steps, tries, seconds = fit_walk(cfg, plan, rate, left(90))
        say(f"  walking {steps} steps ({'the plan' if steps == int(plan['steps']) else 'what the time holds'}), "
            f"up to {tries} walk(s) of about {seconds:.0f} s each")
        # The walk may not outlast the minutes already paid for: the machine stops when they run out.
        walk_seconds = max(60, left(90))
        remote_plan = {"program": ["./ecbench", "gpudp"], "walkers": plan["walkers"], "steps": steps,
                       "dpBits": plan["dpBits"], "stepsPerLaunch": plan.get("stepsPerLaunch", 1024),
                       "tries": tries, "work": "work"}
        say(f"  walking for at most {walk_seconds} s of the {minutes} minutes paid for")
        code, out, err = r.run(
            "cd ~/tenny && cat > plan.json <<'JSON'\n" + json.dumps(remote_plan) + "\nJSON\n"
            f"timeout {walk_seconds} python3 -I solve_rung.py {index} plan.json --out k.json && cat k.json",
            timeout=walk_seconds + 120)
        log.append({"at": now(), "what": "walk", "value": {"code": code, "out": mask(out[-3000:]),
                                                           "err": mask(err[-1500:])}})
        if code != 0:
            raise Stop(f"the walk on the rented machine failed ({code}): {mask((err or out)[-300:])}")
        line = [l for l in out.splitlines() if l.startswith("SOLVED ")]
        if not line:
            raise Stop("the rented machine printed no answer")
        answer = json.loads(line[0][len("SOLVED "):])
        walked = [l for l in out.splitlines() if l.startswith("attempt")]
        where = {"where": "texel", "instance": instance_id, "gpu": cfg["texelGpu"], "minutes": minutes,
                 "usdg": paid_usdg, "fundingTx": paid["fundingTx"], "extraTxs": extra_txs, "steps": steps,
                 "walkers": int(plan["walkers"]), "limbs": limbs, "addsPerSecond": rate,
                 "rate": walked[-1] if walked else ""}
        keep(answer, where)
        return answer, where
    finally:
        if not relock(lk, cfg["rungLockWaitSeconds"]):
            say("  another Tenny run holds the lock; this run goes on without it")
        try:
            store.append("gpu-log.jsonl", {"day": utc_day(), "at": now(), "rung": index,
                                           "instance": instance_id, "steps": log})
        except Exception as e:  # noqa: BLE001
            say(f"  the session log could not be written: {mask(str(e))[:160]}")
        end_rental(texel, instance_id, store)


def check_answer(index, k):
    """The answer against the rung's own curve, here, before anything is sent."""
    from solve_rung import load_rung
    c, P, Q, bits = load_rung(index)
    if c.mul(int(k), P) != Q:
        raise Stop(f"the answer for rung {index} is wrong against the curve; nothing was sent")
    return bits


# ---------------------------------------------------------------- the chain side

def commit_and_reveal(cfg, rpc, chain, sender, store, index, k, salt, attempt):
    """Commits the answer, waits for a later L2 block, simulates the reveal and sends it. The salt and the
    attempt number come from the state, so a run that stops between the two steps picks the same pair up again
    and commits nothing new; a transaction that reverts or is dropped ends the attempt, and the next run takes a
    new salt under a new number."""
    recipient = cfg["vault"]
    h = retry(lambda: rpc.call(cfg["ladder"],
                               calldata("rungHash(uint256,uint256,address,bytes32)", index, int(k), recipient, salt)))
    say(f"  commitment {h} (attempt {attempt})")
    receipt = sender.send(f"rung{index}:commit:{attempt}", cfg["ladder"], calldata("commit(bytes32)", h))
    if receipt is None:
        raise Stop("the commitment did not go through; the next run tries with a new salt")
    if os.environ.get("TENNY_TEST_CRASH") == f"after-commit:{index}":
        raise SystemExit("test crash after the commitment, before the reveal")
    l2 = chain.arb_block()
    until = time.time() + 180
    while chain.arb_block() <= l2 and time.time() < until:
        time.sleep(2)
    data = calldata("revealRung(uint256,uint256,address,bytes32)", index, int(k), recipient, salt)
    failed = sender.simulate(cfg["ladder"], data)
    if failed:
        raise Stop(f"the ladder refuses the reveal: {failed}")
    receipt = sender.send(f"rung{index}:reveal:{attempt}", cfg["ladder"], data)
    if receipt is None:
        raise Stop("the reveal did not go through; the next run tries with a new salt")
    return {"commitHash": h, "revealTx": receipt["transactionHash"]}


def spent_today(store):
    """USDG raw units this job paid sellers today, counted from every payment, finished run or not."""
    day, total = utc_day(), 0
    for x in store.lines("spend.jsonl"):
        if x.get("day") == day:
            total += int(x.get("usdg", 0))
    return total


# ---------------------------------------------------------------- the job

def recover(cfg, store, payer, must=True):
    """Before anything else, whatever today's rung turns out to be: end the rentals earlier runs left behind,
    and bring stranded USDG home. With `must` false (a rung that needs no money) a failure is only reported."""
    if not os.path.exists(cfg["x402Keystore"]):
        return
    try:
        st = store.load()
        for rental in list(st.get("rentals", [])):
            say(f"an earlier run left rental {rental['id']} behind; ending it")
            end_rental(Texel(cfg, payer, []), rental["id"], store)
        if payer.balance() and payer.closed():
            out = payer.refund()
            if out:
                say(f"stranded {out['value']} USDG sent back to the vault, tx {out['transactionHash']}")
    except Stop as e:
        if must:
            raise
        say(f"what an earlier run left behind could not be cleared up: {e}")


def solve(cfg, rpc, chain, sender, store, lk=None):
    st = store.load()
    day = utc_day()
    payer = x402pay.Payer(cfg, rpc, store, sender, chain)
    target = pick_rung(cfg, chain)
    # Whatever happens next, including nothing: a rental or a payment an earlier run left behind is cleared up.
    recover(cfg, store, payer, must=bool(target) and target[1] > cfg["rungCpuMaxBits"])
    if st.get("rungDay") == day and not os.environ.get("TENNY_RUNG_AGAIN"):
        say(f"a rung was already taken today (rung {st.get('rungLast')}); nothing to do")
        return
    if target is None:
        say("no rung within reach is still unfallen; nothing to do")
        return
    index, bits = target
    say(f"rung {index}: {bits} bits")
    work = os.path.join(cfg["stateDir"], f"rung{index}")
    os.makedirs(work, exist_ok=True)
    os.chmod(work, 0o700)
    plan = walk_plan(cfg, bits)
    log = []
    # The answer and its salt are kept before anything is sent, so a run that stops between the commitment and
    # the reveal takes the same pair up again instead of committing a second hash for the same rung.
    st = store.load()
    saved = st.get("rungAnswer") or {}
    if saved.get("rung") == index and saved.get("answer"):
        answer, where, salt = saved["answer"], dict(saved["where"]), saved["salt"]
        attempt = int(saved.get("attempt", 1))
        commit_rec = st.get("sends", {}).get(f"rung{index}:commit:{attempt}", {})
        reveal_rec = st.get("sends", {}).get(f"rung{index}:reveal:{attempt}", {})
        if commit_rec.get("status") not in (None, "0x1"):
            attempt += 1  # the commitment was dropped or reverted: this salt was never committed
            salt = "0x" + os.urandom(32).hex()
        elif reveal_rec.get("done"):
            # The commitment stands; only the reveal under this attempt is spent, so keep the salt and renumber.
            attempt += 1
            st.setdefault("sends", {})[f"rung{index}:commit:{attempt}"] = dict(commit_rec)
        where["usdg"] = 0  # what an earlier day paid is not charged to this day's budget again
        where.pop("fundingTx", None)
        say(f"  the answer from an earlier run is used again ({where['where']}, attempt {attempt})")
        st["rungAnswer"] = dict(saved, salt=salt, attempt=attempt)
        store.save(st)
    else:
        salt, attempt = "0x" + os.urandom(32).hex(), 1

        def keep(found, got):
            """The answer goes to disk the moment it is read, before anything else: it was paid for."""
            state = store.load()
            state["rungAnswer"] = {"rung": index, "answer": found, "where": got, "salt": salt, "attempt": attempt}
            store.save(state)

        if bits <= cfg["rungCpuMaxBits"]:
            answer, where = solve_here(cfg, index, plan, work)
            keep(answer, where)
        else:
            spent = spent_today(store)
            price = int(plan.get("minutes", cfg["rungBlockMinutes"])) * cfg["usdgPerGpuMinute"]
            if spent + price > cfg["gpuDailyUsdg"]:
                raise Stop(f"today's GPU budget does not cover another {price} USDG raw units "
                           f"({spent} of {cfg['gpuDailyUsdg']} already paid)")
            answer, where = solve_on_gpu(cfg, index, bits, plan, work, payer, store, log, keep, lk)
    k = answer["k"]
    check_answer(index, k)
    sent = commit_and_reveal(cfg, rpc, chain, sender, store, index, k, salt, attempt)
    rung = retry(lambda: chain.rung(index))
    record = {"day": day, "at": now(), "rung": index, "bits": bits, "seconds": answer.get("seconds"),
              "attempts": answer.get("attempts"), "where": where.get("where"), "gpu": where.get("gpu"),
              "usdg": where.get("usdg", 0), "fundingTx": where.get("fundingTx"), "extraTxs": where.get("extraTxs"),
              "steps": where.get("steps"), "walkers": where.get("walkers"), "limbs": where.get("limbs"),
              "addsPerSecond": where.get("addsPerSecond"), "rate": where.get("rate"),
              "fell": bool(rung["k"]), "recipient": rung["recipient"], **sent}
    store.append("gpu.jsonl", record)
    st = store.load()
    st["rungDay"] = day
    st["rungLast"] = index
    st.pop("rungAnswer", None)
    store.save(st)
    say(f"rung {index} ({bits} bits) recorded: k found in {answer.get('seconds')} s, reveal {sent['revealTx']}, "
        f"the ladder reads k {'set' if rung['k'] else 'unset'}")


def main():
    if len(sys.argv) != 2 or sys.argv[1] not in ("next", "solve", "refund"):
        sys.exit(__doc__)
    cfg = load_config()
    url = rpc_url(cfg)
    SECRETS.extend([url, url.rsplit("/", 1)[-1], private_file(cfg["passwordFile"]),
                          private_file(cfg["x402PasswordFile"])])
    rpc = Rpc(url)
    cid = int(rpc.req("eth_chainId", []), 16)
    if cid != cfg["chainId"]:
        raise Stop(f"the RPC answers as chain {cid}, not {cfg['chainId']}")
    chain = Chain(cfg, rpc)
    store = Store(cfg["stateDir"])
    sender = Sender(cfg, rpc, store, url)
    command = sys.argv[1]
    if command == "next":
        target = next_rung(cfg, chain)
        if target is None:
            say("no rung within reach is still unfallen")
            return
        index, bits = target
        say(f"rung {index}: {bits} bits, {'this server' if bits <= cfg['rungCpuMaxBits'] else cfg['texelGpu']}, "
            f"plan {json.dumps(walk_plan(cfg, bits))}")
        say(f"spent on GPU today: {spent_today(store)} of {cfg['gpuDailyUsdg']} USDG raw units")
        return
    lk = lock(store, cfg["rungLockWaitSeconds"])
    if lk is None:
        raise Stop("another Tenny run held the lock for too long; the rung job did not start")
    if command == "solve":
        solve(cfg, rpc, chain, sender, store, lk)
    else:
        payer = x402pay.Payer(cfg, rpc, store, sender, chain)
        out = payer.refund()
        say(f"refunded {out['value']} USDG, tx {out['transactionHash']}" if out else "the payer key holds nothing")


if __name__ == "__main__":
    try:
        main()
    except Stop as e:
        say(f"STOPPED: {e}")
        sys.exit(1)
    except Exception as e:  # noqa: BLE001
        say(f"STOPPED: {type(e).__name__}: {mask(str(e))[:400]}")
        sys.exit(1)
