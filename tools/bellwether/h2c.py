"""Reference for BellwetherLadder.sealTest: the speed-test point of a seed on y^2 = x^3 + 7 mod p.

x is the first of h, h + 1, ... (h = seed mod p) with x^3 + 7 a square mod p; y is its root at most (p - 1) / 2.
Usage: h2c.py <p> <seed>, both decimal or 0x hex. Prints the ABI encoding of (x, y) as hex for vm.ffi.
"""
import sys


def sqrt_mod(a, p):
    if p % 4 == 3:
        r = pow(a, (p + 1) // 4, p)
    else:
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
    assert r * r % p == a % p
    return r


def point(p, seed):
    h = seed % p
    d = 0
    while True:
        x = (h + d) % p
        rhs = (x ** 3 + 7) % p
        if rhs != 0 and pow(rhs, (p - 1) // 2, p) == 1:
            y = sqrt_mod(rhs, p)
            return x, min(y, p - y)
        d += 1


if __name__ == "__main__":
    p, seed = int(sys.argv[1], 0), int(sys.argv[2], 0)
    x, y = point(p, seed)
    sys.stdout.write("0x" + x.to_bytes(32, "big").hex() + y.to_bytes(32, "big").hex())
