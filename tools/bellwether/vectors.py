"""Writes the test fixtures of Bellwether from the curves in src/BellwetherCurves.sol.

bellwether.json: the answers of the rungs up to 32 bits (baby-step giant-step) and, for every speed-test curve, a
random k with k * G, so BellwetherLadderTest has known answers.

bellwether-check-cases.json and bellwether-wrong-order-cases.json, the differential vectors of BellwetherCheckTest:

For each rung of 16 bits and more: 60 correct answers (k = 1, 2, 3, n - 3, n - 2, n - 1 and 54 random), and for each
of them the next scalar and the negated target (both wrong), plus k = 0, k = n, k = n + 1 and a target off the curve:
184 vectors per curve. Then, with n set 3 too large, the scalars n, n + 1 and n + 2 against a random point, which the
checker must refuse. The arithmetic is affine and independent of the contract. Deterministic: same files every run.
Usage: python3 -I tools/bellwether/vectors.py (from the repository root).
"""
import json
import math
import random
import re


def rungs():
    src = re.sub(r"\s+", "", open("src/BellwetherCurves.sol").read())
    found = re.findall(r"if\(i==(\d+)\)\{?return\((0x[0-9a-f]+),(0x[0-9a-f]+),(0x[0-9a-f]+),(0x[0-9a-f]+),(0x[0-9a-f]+),(0x[0-9a-f]+)\);", src)
    assert [int(f[0]) for f in found] == list(range(20)), "20 rungs"
    return [tuple(int(v, 16) for v in f[1:]) for f in found]


def speed_curves():
    src = re.sub(r"\s+", "", open("src/BellwetherCurves.sol").read())
    found = re.findall(r"if\(bits==(\d+)&&index==(\d)\)\{?return\((0x[0-9a-f]+),(0x[0-9a-f]+),(0x[0-9a-f]+),(0x[0-9a-f]+)\);", src)
    assert [(int(b), int(i)) for b, i, *_ in found] == [(b, i) for b in (144, 160, 176) for i in range(8)], "24 curves"
    return [(int(b), int(i)) + tuple(int(v, 16) for v in rest) for b, i, *rest in found]


def bsgs(g, t, n, p):
    m = math.isqrt(n) + 1
    table, r = {}, None
    for j in range(m):
        table.setdefault(r, j)
        r = add(r, g, p)
    step = mul(m, g, p)
    back = (step[0], (p - step[1]) % p)
    for i in range(m):
        if t in table:
            return (i * m + table[t]) % n
        t = add(t, back, p)
    raise RuntimeError("no logarithm")


def add(a, b, p):
    if a is None:
        return b
    if b is None:
        return a
    if a[0] == b[0] and (a[1] + b[1]) % p == 0:
        return None
    if a == b:
        lam = 3 * a[0] * a[0] * pow(2 * a[1], -1, p) % p
    else:
        lam = (b[1] - a[1]) * pow(b[0] - a[0], -1, p) % p
    x = (lam * lam - a[0] - b[0]) % p
    return x, (lam * (a[0] - x) - a[1]) % p


def mul(k, g, p):
    r = None
    for bit in bin(k)[2:]:
        r = add(r, r, p)
        if bit == "1":
            r = add(r, g, p)
    return r


def on_curve(x, y, p):
    return (y * y - x ** 3 - 7) % p == 0


def main():
    rnd = random.Random("bellwether vectors")
    cases = {key: [] for key in ("p", "n", "gx", "gy", "px", "py", "k", "ok", "bits")}
    wrong = {key: [] for key in ("p", "n", "gx", "gy", "px", "py", "k")}

    def case(p, n, g, t, k, ok):
        assert (t is not None and on_curve(t[0], t[1], p) and 1 <= k < n and mul(k, g, p) == t) == ok
        for key, v in zip(("p", "n", "gx", "gy", "px", "py", "k"), (p, n, g[0], g[1], t[0], t[1], k)):
            cases[key].append(str(v))
        cases["ok"].append(ok)
        cases["bits"].append(p.bit_length())

    for p, n, px, py, _, _ in rungs():
        if p.bit_length() < 16:
            continue
        g = (px, py)
        assert mul(n, g, p) is None
        ks = [1, 2, 3, n - 3, n - 2, n - 1] + [rnd.randrange(4, n - 3) for _ in range(54)]
        for k in ks:
            t = mul(k, g, p)
            case(p, n, g, t, k, True)
            case(p, n, g, t, k + 1, False)
            case(p, n, g, (t[0], (p - t[1]) % p), k, False)
        case(p, n, g, g, 0, False)
        case(p, n, g, g, n, False)
        case(p, n, g, g, n + 1, False)
        off = (g[0], (g[1] + 1) % p)
        assert not on_curve(off[0], off[1], p)
        case(p, n, g, off, ks[6], False)
        target = mul(rnd.randrange(3, n - 3), g, p)
        for k in (n, n + 1, n + 2):
            for key, v in zip(("p", "n", "gx", "gy", "px", "py", "k"), (p, n + 3, g[0], g[1], target[0], target[1], k)):
                wrong[key].append(str(v))
    json.dump(cases, open("test/fixtures/bellwether-check-cases.json", "w"), separators=(",", ":"))
    json.dump(wrong, open("test/fixtures/bellwether-wrong-order-cases.json", "w"), separators=(",", ":"))
    answers = {"rungs": [], "speed": []}
    for i, (p, n, px, py, qx, qy) in enumerate(rungs()):
        if p.bit_length() > 32:
            break
        k = bsgs((px, py), (qx, qy), n, p)
        assert mul(k, (px, py), p) == (qx, qy)
        answers["rungs"].append({"index": i, "bits": p.bit_length(), "k": str(k)})
    for bits, index, p, n, gx, gy in speed_curves():
        k = rnd.randrange(1, n)
        q = mul(k, (gx, gy), p)
        answers["speed"].append({"bits": bits, "index": index, "k": str(k), "qx": str(q[0]), "qy": str(q[1])})
    json.dump(answers, open("test/fixtures/bellwether.json", "w"), indent=1)
    print(len(cases["p"]), "vectors,", sum(cases["ok"]), "correct;", len(wrong["p"]), "wrong-order vectors")


if __name__ == "__main__":
    main()
