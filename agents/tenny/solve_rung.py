"""Solves one Bellwether ladder rung: a kangaroo walk in the C or CUDA program, the answer recovered and
checked here. The curve comes from rung_curves.json, taken from the ladder's own library source.

Usage: solve_rung.py <rung> <params.json> [--out k.json]

The params file names the program to run and the walk size:
  {"program": ["./ecbench_cpu", "cpu"], "walkers": 4096, "steps": 100000, "dpBits": 12, "tries": 6}
A gpu program takes ["./ecbench", "gpudp"], which walks `walkers` points in batches of 64 per thread, in
launches of `stepsPerLaunch` steps each (1024 by default: a launch per 64 steps spends most of its time
reloading the walkers from memory).
Printed on success: a json line with the rung, k and how long the walk took. The answer is checked against
the curve before it is printed, so a wrong k is never reported.
"""
import json
import os
import random
import subprocess
import sys
import time
from collections import defaultdict

M64 = (1 << 64) - 1
R_TABLE = 32
HERE = os.path.dirname(os.path.abspath(__file__))


def splitmix(state):
    state = (state + 0x9E3779B97F4A7C15) & M64
    z = state
    z = ((z ^ (z >> 30)) * 0xBF58476D1CE4E5B9) & M64
    z = ((z ^ (z >> 27)) * 0x94D049BB133111EB) & M64
    return state, z ^ (z >> 31)


class Curve:
    def __init__(self, p, n):
        self.p, self.n = p, n
        self.N = (p.bit_length() + 63) // 64
        self.Rm = pow(2, 64 * self.N, p)

    def add(self, P, Q):
        p = self.p
        if P is None:
            return Q
        if Q is None:
            return P
        if P[0] == Q[0]:
            if (P[1] + Q[1]) % p == 0:
                return None
            l = 3 * P[0] * P[0] * pow(2 * P[1], -1, p) % p
        else:
            l = (Q[1] - P[1]) * pow(Q[0] - P[0], -1, p) % p
        x = (l * l - P[0] - Q[0]) % p
        return x, (l * (P[0] - x) - P[1]) % p

    def mul(self, k, P):
        R = None
        k %= self.n
        while k:
            if k & 1:
                R = self.add(R, P)
            P = self.add(P, P)
            k >>= 1
        return R

    def mont(self, v):
        return v * self.Rm % self.p

    def limbs(self, v):
        return [(v >> (64 * i)) & M64 for i in range(self.N)]


def jump_scalars(seed0):
    st, out = seed0 ^ 0xA5A5A5A5A5A5A5A5, []
    for _ in range(R_TABLE):
        st, v = splitmix(st)
        out.append(v | 1)
    return out


def write_params(path, c, G, T, dp_bits, seed0):
    J = [c.mul(s, G) for s in jump_scalars(seed0)]
    h = lambda v: " ".join(f"{x:x}" for x in c.limbs(v))
    lines = [str(c.N), h(c.p), f"{(-pow(c.p, -1, 1 << 64)) & M64:x}", h(c.Rm % c.p), h(c.p - 2),
             h(c.mont(G[0])), h(c.mont(G[1])), h(c.mont(T[0])), h(c.mont(T[1])),
             f"{R_TABLE} {(1 << dp_bits) - 1:x} {seed0:x}"]
    for P in J:
        lines += [h(c.mont(P[0])), h(c.mont(P[1]))]
    open(path, "w").write("\n".join(lines) + "\n")
    return J


def start_scalars(seed):
    st, s = splitmix(seed)
    st, t = splitmix(st)
    return s | 1, t | 1


def replay(c, G, T, J, js, seed, steps):
    s, t = start_scalars(seed)
    P = c.add(c.mul(s, G), c.mul(t, T))
    a = s
    for _ in range(steps):
        r = (c.mont(P[0]) & M64) % R_TABLE
        P = c.add(P, J[r])
        a += js[r]
    return P, a % c.n, t


def load_rung(index):
    data = json.load(open(os.path.join(HERE, "rung_curves.json")))["rungs"][str(index)]
    c = Curve(int(data["p"]), int(data["n"]))
    P = tuple(int(v) for v in data["P"])
    Q = tuple(int(v) for v in data["Q"])
    if (P[1] * P[1] - P[0] ** 3 - 7) % c.p or (Q[1] * Q[1] - Q[0] ** 3 - 7) % c.p:
        sys.exit("a rung point is not on y^2 = x^3 + 7")
    return c, P, Q, data["bits"]


def small_search(c, P, Q):
    """Walks the whole group for a rung too small for the walk program (its tiny group hits infinity)."""
    R = P
    for k in range(1, c.n):
        if R == Q:
            return k
        R = c.add(R, P)
    return None


def one_walk(c, P, Q, prog, walkers, steps, dp_bits, work, steps_per_launch=1024):
    seed0 = random.SystemRandom().getrandbits(48)
    params = os.path.join(work, "params.txt")
    J = write_params(params, c, P, Q, dp_bits, seed0)
    js = jump_scalars(seed0)
    if prog[-1] == "gpudp":
        batch, spl = 64, max(1, min(steps, steps_per_launch))
        threads = max(128, walkers // batch)
        if threads % 128:
            raise SystemExit(f"walkers must be a multiple of {128 * batch} for the gpu program, not {walkers}")
        # threads, steps per launch, launches, batch: threads * batch is the number of walkers.
        args = [str(threads), str(spl), str(max(1, steps // spl)), str(batch)]
    else:
        args = [str(walkers), str(steps)]
    r = subprocess.run([*prog, params, *args], capture_output=True, text=True)
    if r.returncode != 0:
        sys.stderr.write(r.stderr)
        raise SystemExit(f"the walk program failed ({r.returncode})")
    rate = [l for l in r.stdout.splitlines() if l.startswith("RATE")]
    if rate and "overflow=1" in rate[0]:
        sys.stderr.write("the distinguished-point buffer overflowed: " + rate[0] + "\n")
        return None, rate[0]
    seen = defaultdict(list)
    for ln in r.stdout.splitlines():
        if ln.startswith("DP "):
            _, w, st, *x = ln.split()
            seen["".join(x)].append((int(w), int(st)))
    for hits in seen.values():
        ws = {}
        for w, st in hits:
            ws.setdefault(w, st)
        if len(ws) < 2:
            continue
        (wa, sa), (wb, sb) = list(ws.items())[:2]
        Pa, aa, ta = replay(c, P, Q, J, js, seed0 + wa, sa)
        Pb, ab, tb = replay(c, P, Q, J, js, seed0 + wb, sb)
        if Pa is None or Pb is None or Pa[0] != Pb[0]:
            continue
        if Pa[1] != Pb[1]:
            ab, tb = -ab, -tb
        if (ta - tb) % c.n == 0:
            continue
        k = (ab - aa) * pow(ta - tb, -1, c.n) % c.n
        if c.mul(k, P) == Q:
            return k, rate[0] if rate else ""
    return None, rate[0] if rate else ""


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    index = int(sys.argv[1])
    o = json.load(open(sys.argv[2]))
    out = None
    if "--out" in sys.argv:
        out = sys.argv[sys.argv.index("--out") + 1]
    c, P, Q, bits = load_rung(index)
    work = o.get("work") or os.path.join(HERE, "work")
    os.makedirs(work, exist_ok=True)
    started = time.time()
    if c.n < (1 << 20):
        k = small_search(c, P, Q)
        if k is None:
            sys.exit(f"rung {index} ({bits} bits) has no answer in its group")
        rec = {"rung": index, "bits": bits, "k": str(k), "seconds": round(time.time() - started, 3), "attempts": 1}
        if out:
            json.dump(rec, open(out, "w"))
        print("SOLVED " + json.dumps(rec))
        return
    dp_bits = int(o["dpBits"])
    for attempt in range(1, int(o.get("tries", 6)) + 1):
        k, rate = one_walk(c, P, Q, list(o["program"]), int(o["walkers"]), int(o["steps"]), dp_bits, work,
                           int(o.get("stepsPerLaunch", 1024)))
        print(f"attempt {attempt}: {rate}", flush=True)
        if k is None and "overflow=1" in (rate or ""):
            dp_bits += 2  # the same mask would overflow the buffer again
            print(f"  distinguished points now every 2^{dp_bits} steps", flush=True)
        if k is not None:
            took = round(time.time() - started, 3)
            rec = {"rung": index, "bits": bits, "k": str(k), "seconds": took, "attempts": attempt}
            if out:
                json.dump(rec, open(out, "w"))
            print("SOLVED " + json.dumps(rec))
            return
    sys.exit(f"rung {index} ({bits} bits) not solved in {o.get('tries', 6)} walks")


if __name__ == "__main__":
    main()
