"""Check every curve without PARI: n prime (Miller-Rabin), n in the Hasse interval, n > 4*sqrt(p),
and n*P = O for each listed point. Together these prove #E(F_p) = n."""
import json, math, random
from pathlib import Path

HERE = Path(__file__).resolve().parent


def is_probable_prime(n, rounds=64):
    if n < 2: return False
    for q in (2, 3, 5, 7, 11, 13, 17, 19, 23, 29, 31, 37):
        if n % q == 0: return n == q
    d, s = n - 1, 0
    while d % 2 == 0: d //= 2; s += 1
    rng = random.Random(n)
    for _ in range(rounds):
        a = rng.randrange(2, n - 1)
        x = pow(a, d, n)
        if x in (1, n - 1): continue
        for _ in range(s - 1):
            x = x * x % n
            if x == n - 1: break
        else:
            return False
    return True


def sqrt_mod(a, p):
    """Tonelli-Shanks."""
    a %= p
    if a == 0: return 0
    assert pow(a, (p - 1) // 2, p) == 1
    if p % 4 == 3: return pow(a, (p + 1) // 4, p)
    q, s = p - 1, 0
    while q % 2 == 0: q //= 2; s += 1
    z = 2
    while pow(z, (p - 1) // 2, p) != p - 1: z += 1
    m, c, t, r = s, pow(z, q, p), pow(a, q, p), pow(a, (q + 1) // 2, p)
    while t != 1:
        i, t2 = 0, t
        while t2 != 1: t2 = t2 * t2 % p; i += 1
        b = pow(c, 1 << (m - i - 1), p)
        m, c, t, r = i, b * b % p, t * b * b % p, r * b % p
    return r


def add(P, Q, p):
    if P is None: return Q
    if Q is None: return P
    if P[0] == Q[0] and (P[1] + Q[1]) % p == 0: return None
    if P == Q: l = 3 * P[0] * P[0] * pow(2 * P[1], -1, p) % p
    else: l = (Q[1] - P[1]) * pow(Q[0] - P[0], -1, p) % p
    x = (l * l - P[0] - Q[0]) % p
    return x, (l * (P[0] - x) - P[1]) % p


def mul(k, P, p):
    R = None
    while k:
        if k & 1: R = add(R, P, p)
        P = add(P, P, p); k >>= 1
    return R


def decompress(c, p):
    x = int(c[2:], 16)
    y = sqrt_mod(x ** 3 + 7, p)
    if y % 2 != int(c[:2], 16) - 2: y = p - y
    assert (y * y - x ** 3 - 7) % p == 0
    return x, y


rows = [(r["bits"], int(r["p"]), int(r["n"]), [r["P"], r["Q"]]) for r in json.load(open(HERE / "paper_curves.json"))]
rows += [(r["bits"], int(r["p"]), int(r["n"]), [r["G"]]) for r in json.load(open(HERE / "speed_curves.json"))]
checked = 0
for bits, p, n, pts in rows:
    if bits < 16:
        continue  # toy sizes: 4*sqrt(p) is not below n
    assert is_probable_prime(p) and is_probable_prime(n), bits
    assert abs(p + 1 - n) <= 2 * math.isqrt(p) + 2, bits
    assert n > 4 * (math.isqrt(p) + 1), bits
    for c in pts:
        assert mul(n, decompress(c, p), p) is None, (bits, c)
        checked += 1
print("#E = n proven (n prime, Hasse, n > 4 sqrt p, n*P = O) for", checked, "points on", sum(1 for r in rows if r[0] >= 16), "curves")
